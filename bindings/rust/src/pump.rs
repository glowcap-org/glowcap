//! The byte-fed embedder pump choreography the [`Session`](crate::Session)
//! drives: read transport packets, hand them to the core's packet surface
//! (`glowcap_host_session_feed_packet`, which owns framing), drain the
//! host's action queue, and write what `glowcap_host_session_take_packet`
//! drains. CapTP verbs, hosting, and vows stay on `Session`. This module owns
//! the conn byte path (handshake, serve loop, feed, the writer task, flush,
//! feed-refusal, EOF / `glowcap_host_session_transport_closed`).
//!
//! Reading and writing are separate tasks. A drain that awaited its own write
//! would stop reading whenever the transport's buffer was full, and two peers
//! doing that over one bounded channel each wait for the other to read. The
//! core bounds each session's outbound queue and refuses input past its
//! high-water mark, so the reader needs no second bound of its own.

use std::rc::Rc;

use crate::host::{check_host, host_last_error};
use crate::session_shared::{SessionShared, io_err};
use crate::sys::host as ffi;
use crate::{AbortDomain, AbortInfo, Error, Result, sys};

pub(crate) mod writer;

/// Drive a freshly opened connection's keyed handshake to an open session.
/// The signed `op:start-session` was encoded by the open. Its FLUSH is on the
/// action queue, so the drain puts it on the wire first. The core stops
/// consuming at the frame that opens the session, so a fast partner's
/// application frames coalesced behind start-session stay buffered until the
/// Host-owned resume step: otherwise a pipelined fetch would answer before
/// the object it names exists. Abandonment on failure stays on
/// `Session::establish`.
#[cfg(any(test, feature = "async"))]
pub(crate) async fn run_handshake(shared: &Rc<SessionShared>, retained_dial: bool) -> Result<()> {
	shared.host.drain_for_session().await;
	handshake_live(shared, retained_dial)?;
	let channel = shared.pump()?;
	let Some(mut reader) = channel.reader.borrow_mut().take() else {
		return Err(Error::with_detail(
			sys::ERR_INTERNAL,
			"the connection's read half is already taken".to_string(),
		));
	};
	let result = async {
		while !shared.handshake_open() {
			handshake_live(shared, retained_dial)?;
			let (end, error) = match reader.read().await {
				Ok(Some(chunk)) => {
					feed(shared, chunk).await?;
					continue;
				}
				Ok(None) => (sys::TRANSPORT_ENDED, None),
				Err(error) => (sys::TRANSPORT_READ_FAILED, Some(io_err(error))),
			};
			shared.report_transport_closed(end, error)?;
			shared.terminal_result()?;
			return Err(Error::with_detail(
				sys::ERR_CLOSED,
				"connection closed during the OCapN handshake".to_string(),
			));
		}
		handshake_live(shared, retained_dial)
	}
	.await;
	if !channel.retiring.get() && !shared.released.get() {
		*channel.reader.borrow_mut() = Some(reader);
	}
	result
}

#[cfg(any(test, feature = "async"))]
pub(crate) fn handshake_live(shared: &SessionShared, retained_dial: bool) -> Result<()> {
	// FLUSH failures are session-scoped: the Host action drain retains them and
	// keeps other sessions progressing. Observe that outcome before claiming a
	// read half that retirement may already have released.
	shared.terminal_result()?;
	let closed = shared.released.get() || shared.pump()?.retiring.get() || shared.close_delivered();
	let closing = if !closed && retained_dial && shared.host.closing() {
		// FINISH seals new work but preserves the ticket that owns this
		// handshake. The core session state changes when cancellation wins.
		input_already_closed(shared)?
	} else {
		shared.closing()
	};
	if closed || closing {
		return Err(Error::with_detail(
			sys::ERR_CLOSED,
			"connection closed during the OCapN handshake".into(),
		));
	}
	Ok(())
}

/// Run the inbound loop: read packets and hand them to the core
/// (behaviors run and vow completions queue inside the feed), then
/// drain the action queue. Returns when the connection closes cleanly. The end
/// of the partner's stream stops only the reading, so what the Host queued is
/// written before the transport is reported closed. A transport or protocol
/// error ends the loop at once. The teardown below breaks the vows.
pub(crate) async fn serve_loop(shared: Rc<SessionShared>) -> Result<()> {
	let channel = shared.pump()?;
	let Some(mut reader) = channel.reader.borrow_mut().take() else {
		return Err(Error::with_detail(
			sys::ERR_INTERNAL,
			"the connection's read half is already taken".to_string(),
		));
	};
	let outcome: Result<()> = async {
		resume_feed(&shared).await?;
		loop {
			if shared.released.get() || shared.close_delivered() {
				return Ok(());
			}
			tokio::select! {
				biased;
				_ = shared.closed.notified() => return Ok(()),
				read = reader.read() => {
					match read {
						Ok(None) => return writer::write_remaining(&shared).await, // clean EOF
						Ok(Some(_)) if shared.close_delivered() => return Ok(()),
						Ok(Some(chunk)) => feed(&shared, chunk).await?,
						// The Host judges what the failed read cost. When
						// that is nothing, the writer finishes the pass it
						// has begun and closes the transport once a drain
						// delivers the CLOSE.
						Err(error) => {
							shared.report_transport_closed(sys::TRANSPORT_READ_FAILED, Some(io_err(error)))?;
							if shared.wire_failure.borrow().is_none() {
								drained(&shared).await;
								return Ok(());
							}
							shared.close_transport();
							// Route the broken calls' FAIL completions before `serve` returns.
							shared.host.drain_for_session().await;
							return shared.terminal_result();
						}
					}
				}
			}
		}
	}
	.await;
	// A feed refusal already wrote the typed op:abort for the partner. Preserve
	// that primary error while teardown carries the local consequence.
	// The wire is gone: the close reports it to the core, which retires the
	// session and settles pending work, and then releases the connection.
	// Idempotent with an application `close()`. A delivered CLOSE already
	// retired the session, and its writer owns the transport close.
	if !shared.released.get() && !channel.retiring.get() && !shared.close_delivered() {
		match outcome {
			// A refused feed recorded its own failure. Any other error is a write
			// that could not finish.
			Err(error) if shared.wire_failure.borrow().is_none() => shared.fail_write(error),
			_ => shared.close_transport(),
		}
		// Route the broken calls' FAIL completions before `serve` returns.
		shared.host.drain_for_session().await;
	}
	// Once the session has ended, what stopped the reader only follows from
	// that end, so this returns the one failure that every close does.
	shared.terminal_result()
}

/// Wait for a drain to finish, or for this session to close.
async fn drained(shared: &SessionShared) {
	let closed = shared.closed.notified();
	tokio::pin!(closed);
	closed.as_mut().enable();
	if shared.released.get() || shared.pump().is_ok_and(|channel| channel.retiring.get()) {
		return;
	}
	tokio::select! {
		biased;
		() = shared.host.drained() => {}
		() = closed => {}
	}
}

/// Feed one transport packet. The core dispatches a complete message-framed
/// packet or delimits an arbitrary byte-stream chunk, enforcing its frame cap,
/// and dispatches it
/// (behavior trampolines fire and completions queue inside), then the
/// actions the dispatch queued drain. The library owns the unconsumed tail,
/// a partial frame straddling two reads stays buffered in the session, so
/// one borrowed call moves the whole chunk. The serve loop resumes any
/// retained tail through `resume_feed`.
pub(crate) async fn feed(shared: &Rc<SessionShared>, chunk: &[u8]) -> Result<()> {
	loop {
		if shared.released.get() {
			return Ok(());
		}
		let input_was_closed = input_already_closed(shared)?;
		// SAFETY: `shared.ptr.get()` is this `SessionShared`'s `GlowcapHostSession` handle, live because
		// `shared.released` is false (checked above) and only the session's teardown releases it; `chunk` is a borrowed
		// slice, passed as null when empty, whose pointer and length stay live for the call, and the callee buffers any
		// unconsumed tail itself.
		let rc = unsafe {
			ffi::glowcap_host_session_feed_packet(
				shared.ptr.get(),
				if chunk.is_empty() {
					std::ptr::null()
				} else {
					chunk.as_ptr()
				},
				chunk.len(),
			)
		};
		crate::finalizer::drain();
		// Fed bytes can advance close-relevant state (a partner's finish
		// acknowledgment, a settle) even when the drain below finds nothing
		// queued, so every feed wakes the parked close drivers itself.
		shared.host.note_close_activity();
		// Cancellation can condemn ingress before its CLOSE action is delivered.
		// That pre-existing admission barrier is not a new wire failure.
		if rc == sys::OK || (rc == sys::ERR_CLOSED && input_was_closed) {
			break;
		}
		if rc == sys::WOULD_BLOCK {
			await_outbound_room(shared).await?;
		} else {
			feed_refused(shared, rc).await?;
		}
	}
	shared.host.drain_for_session().await;
	Ok(())
}

/// The core refused input until its outbound queue drains below the
/// high-water mark. Drain queued work into frames, then wait for the writer to
/// take them before the caller feeds again.
async fn await_outbound_room(shared: &Rc<SessionShared>) -> Result<()> {
	drained(shared).await;
	let covering = writer::request_flush(shared)?;
	writer::written(shared, covering).await
}

/// Resume input the Host retained: frames held behind the handshake open, or
/// input held while the session sat at its outbound high-water mark (a
/// would-block waits for outbound room and retries).
async fn resume_feed(shared: &Rc<SessionShared>) -> Result<()> {
	loop {
		if shared.released.get() {
			return Ok(());
		}
		let input_was_closed = input_already_closed(shared)?;
		// SAFETY: as `feed` above, for the session handle; the call takes no other argument.
		let rc = unsafe { ffi::glowcap_host_session_resume_feed(shared.ptr.get()) };
		crate::finalizer::drain();
		shared.host.note_close_activity();
		// A session that was already ending answers CLOSED too. The held input
		// failed only when the Host names a cause.
		if rc == sys::OK || (rc == sys::ERR_CLOSED && (input_was_closed || last_abort(shared)?.is_none())) {
			break;
		}
		match rc {
			sys::WOULD_BLOCK => await_outbound_room(shared).await?,
			// The code says only that the session is over.
			sys::ERR_CLOSED => end_refused(shared, shared.host_failure()).await?,
			_ => feed_refused(shared, rc).await?,
		}
	}
	shared.host.drain_for_session().await;
	Ok(())
}

/// Observe the core's admission phase before input, only during local close.
/// FINISH still permits input and its new failures must remain observable.
fn input_already_closed(shared: &SessionShared) -> Result<bool> {
	if !shared.closing() {
		return Ok(false);
	}
	shared.ended()
}

/// Act on a refused feed. An internal error with no last-abort took no input
/// for want of memory, so this returns `Ok` at the Host's next tick and the
/// caller feeds the same bytes again. Any other refusal ends the session, and
/// last_error / last_abort are captured before another verb can clobber them.
async fn feed_refused(shared: &Rc<SessionShared>, rc: i32) -> Result<()> {
	let message = host_last_error();
	let mut cause = crate::sys::GlowcapBreakCause::default();
	// SAFETY: writes the live local descriptor from this thread's slot.
	unsafe { ffi::glowcap_host_last_error_cause(&mut cause) };
	let (abort, abort_failure) = match last_abort(shared) {
		Ok(abort) => (abort, None),
		Err(error) => (None, Some(error)),
	};
	if rc == sys::ERR_INTERNAL && abort.is_none() && abort_failure.is_none() {
		return await_memory(shared).await;
	}
	let mut primary = Error::with_transport_detail(rc, message)
		.with_raw_cause(cause)
		.with_abort(abort);
	if let Some(error) = abort_failure {
		primary = primary.with_secondary(error);
	}
	end_refused(shared, primary).await
}

/// End the session with `primary`, the failure of the input the Host refused.
/// The shared action drain runs first, so the projected op:abort (and any
/// CLOSE/FAIL queued with it) leave through the same spine as a steady FLUSH:
/// not a private output-drain path.
async fn end_refused(shared: &Rc<SessionShared>, primary: Error) -> Result<()> {
	// Publish before the final drain can retire the Session. Terminal observers
	// must see this refusal even when abort delivery fails on the writer task.
	shared.record_wire_failure(primary);
	drained(shared).await;
	let unwritten = match writer::request_flush(shared) {
		Ok(covering) => writer::written(shared, covering).await.err(),
		Err(error) => Some(error),
	};
	if let Some(error) = unwritten {
		shared.record_wire_consequence(error);
	}
	Err(shared
		.terminal_result()
		.expect_err("the refused feed recorded its cause"))
}

/// Wait for the Host's next tick, to ask again for what it had no memory for.
/// Fails when the transport closes first.
async fn await_memory(shared: &SessionShared) -> Result<()> {
	tokio::select! {
		biased;
		() = shared.closed.notified() => Err(Error::from_code(sys::ERR_CLOSED)),
		() = shared.host.next_tick() => Ok(()),
	}
}

/// The typed cause of this CapTP session's most recent local dispatch failure,
/// or `None` when none has been recorded. The flat per-feed error code
/// names the failure family. This names the member.
pub(crate) fn last_abort(shared: &SessionShared) -> Result<Option<AbortInfo>> {
	if shared.released.get() {
		return Ok(None);
	}
	// SAFETY: `GlowcapLastAbort` is a plain C struct of integers and null pointers; all-zero is a valid value, and the
	// callee fills it before it is read.
	let mut raw: sys::GlowcapLastAbort = unsafe { core::mem::zeroed() };
	// SAFETY: `shared.ptr.get()` is this `SessionShared`'s `GlowcapHostSession` handle, live because `shared.released`
	// is false (checked above) and only the session's teardown releases it; `raw` is an out-parameter the callee fills.
	let rc = unsafe { ffi::glowcap_host_session_last_abort(shared.ptr.get(), &mut raw) };
	if rc == sys::WOULD_BLOCK {
		return Ok(None); // no abort recorded
	}
	crate::host::check_host(rc)?;
	// The C views are process-static; copy them into owned strings so the
	// info outlives any later host call.
	let text = |ptr: *const u8, len: usize| -> String {
		if ptr.is_null() || len == 0 {
			String::new()
		} else {
			// SAFETY: `ptr` is non-null and `len` nonzero (checked above), and the callee filled them in `raw` as
			// process-static views that stay valid for the whole call, so the slice is copied out before returning.
			String::from_utf8_lossy(unsafe { core::slice::from_raw_parts(ptr, len) }).into_owned()
		}
	};
	Ok(Some(AbortInfo {
		domain: AbortDomain::from_abi(raw.domain)?,
		kind: (raw.has_kind != 0).then(|| text(raw.kind_name, raw.kind_name_len)),
		message: text(raw.message, raw.message_len),
		error_name: text(raw.error_name, raw.error_name_len),
		abort_delivery_error_name: (!raw.abort_delivery_error_name.is_null() && raw.abort_delivery_error_name_len != 0)
			.then(|| text(raw.abort_delivery_error_name, raw.abort_delivery_error_name_len)),
		secondary_error_name: (!raw.secondary_error_name.is_null() && raw.secondary_error_name_len != 0)
			.then(|| text(raw.secondary_error_name, raw.secondary_error_name_len)),
		secondary_error_count: raw.secondary_error_count,
	}))
}

/// Drain each Host-selected transport packet. The managed frame stays owned
/// across the write and is released afterward. A byte stream writes the stack
/// prefix then the borrowed frame. A message channel accepts the packet as one
/// unit. The binding neither copies the frame nor chooses its framing.
///
/// The session's writer task is the only caller, and it holds the write half's
/// lock for the pass, so frames leave in submission order. That does not make
/// one write atomic: `write_all` is not cancellation-safe, so dropping the
/// writer part-way through a frame, as a runtime shutting down does, leaves a
/// partial frame on the wire. The partner's framing cannot recover from that, so
/// the frame stays counted as unwritten and the session refuses to write again
/// rather than appending to a stream nobody can parse.
///
/// Every frame of the pass counts until one flush ends it, because a buffering
/// transport may hold any of them. The pass takes no frame once the
/// Host has the report that the channel is gone.
pub(crate) async fn flush_outbound(shared: &Rc<SessionShared>) -> Result<()> {
	let channel = shared.pump()?;
	let guard = channel.writer.lock().await;
	if channel.unwritten.get() != 0 {
		return Err(Error::from_code(sys::ERR_CLOSED));
	}
	let mut guard = WriterLease {
		inner: guard,
		channel,
		released: &shared.released,
	};
	loop {
		if shared.released.get() {
			return Ok(());
		}
		if channel.close_reported.get() {
			break;
		}
		// SAFETY: `GlowcapManagedFrame` is a plain C struct of integers, null pointers, and an `Option` function
		// pointer; all-zero is a valid value, and the callee fills it before it is read.
		let mut raw: sys::GlowcapManagedFrame = unsafe { core::mem::zeroed() };
		let mut prefix = [0u8; sys::HOST_OUTBOUND_PREFIX_CAP];
		let mut prefix_len = 0usize;
		// SAFETY: `shared.ptr.get()` is this `SessionShared`'s `GlowcapHostSession` handle, live because
		// `shared.released` is false (checked above) and only the session's teardown releases it; `raw`, `prefix`, and
		// `prefix_len` are locals live for the call, with `prefix` writable for `prefix.len()` bytes, and the callee
		// fills `raw` and `prefix_len`.
		let rc = unsafe {
			ffi::glowcap_host_session_take_packet(
				shared.ptr.get(),
				&mut raw,
				prefix.as_mut_ptr(),
				prefix.len(),
				&mut prefix_len,
			)
		};
		if rc == sys::WOULD_BLOCK {
			break;
		}
		if let Err(refused) = check_host(rc) {
			failed_take(shared, rc, refused).await?;
			continue;
		}
		let frame = FrameGuard(raw);
		channel.unwritten.set(channel.unwritten.get().saturating_add(1));
		let Some(sink) = guard.inner.as_mut() else {
			return Ok(()); // the transport is gone; the frame is released
		};
		// The take made room that held input may be waiting for, and only a
		// drain runs that input. Scheduled before the write, it does not wait
		// for the partner to read.
		shared.host.kick_committed();
		write_or_closed(shared, sink, &prefix[..prefix_len], frame.bytes()).await?;
	}
	// Only a pass that took a frame owns a flush. An empty one may race
	// transport EOF, and touching the retired writer then would turn a clean
	// peer close into a synthetic I/O failure.
	if channel.unwritten.get() != 0 {
		if let Some(sink) = guard.inner.as_mut() {
			flush_or_closed(shared, sink).await?;
		}
		channel.unwritten.set(0);
	}
	Ok(())
}

/// Act on a failed take, by the rule stated at
/// `glowcap_host_session_take_packet`. Returns `Ok` when the frame is still
/// queued and the pass should ask again, at the Host's next tick. Any other
/// failure ends the session. Nothing was written, so this side lets go of a
/// transport that did not fail, and the Host's answer to that names the failure
/// when the session has one.
async fn failed_take(shared: &Rc<SessionShared>, rc: i32, refused: Error) -> Result<()> {
	match rc {
		sys::ERR_INTERNAL if last_abort(shared)?.is_none() => return await_memory(shared).await,
		// The Host refused the call itself and holds no failure to name.
		sys::ERR_NULL_POINTER | sys::ERR_INVALID_ARGUMENT | sys::ERR_BUFFER_TOO_SMALL => {
			shared.record_wire_failure(refused.clone());
		}
		_ => {}
	}
	shared.close_transport();
	Err(refused)
}

async fn write_or_closed(
	shared: &SessionShared,
	sink: &mut crate::channel::Writer,
	prefix: &[u8],
	body: &[u8],
) -> Result<()> {
	tokio::select! {
		biased;
		_ = shared.closed.notified() => Err(Error::from_code(sys::ERR_CLOSED)),
		result = sink.write(prefix, body) => result.map_err(io_err),
	}
}

async fn flush_or_closed(shared: &SessionShared, sink: &mut crate::channel::Writer) -> Result<()> {
	tokio::select! {
		biased;
		_ = shared.closed.notified() => Err(Error::from_code(sys::ERR_CLOSED)),
		result = sink.flush() => result.map_err(io_err),
	}
}

// Own the async writer lock for one drain. Session close cannot synchronously
// take that lock while a write awaits, so the lease itself retires the sink
// when close raced it or a frame was left unwritten.
struct WriterLease<'a> {
	inner: tokio::sync::MutexGuard<'a, Option<crate::channel::Writer>>,
	channel: &'a crate::session_shared::ChannelWire,
	released: &'a std::cell::Cell<bool>,
}

impl Drop for WriterLease<'_> {
	fn drop(&mut self) {
		if self.released.get() || self.channel.retiring.get() || self.channel.unwritten.get() != 0 {
			*self.inner = None;
		}
	}
}

// Holds one drained managed frame across the awaited transport write and
// releases it after: the zero-copy outbound path.
struct FrameGuard(sys::GlowcapManagedFrame);

impl FrameGuard {
	fn bytes(&self) -> &[u8] {
		if self.0.bytes.is_null() || self.0.len == 0 {
			&[]
		} else {
			// SAFETY: `self.0` was filled by the successful `take_packet` call and is owned by this `FrameGuard` until
			// its `Drop`, so a nonzero `len` means `bytes` points to `len` readable bytes that outlive the `&self`
			// borrow.
			unsafe { core::slice::from_raw_parts(self.0.bytes, self.0.len) }
		}
	}
}

impl Drop for FrameGuard {
	fn drop(&mut self) {
		// SAFETY: `self.0` is the managed frame `take_packet` filled, released exactly once here and only after the
		// borrowed bytes are no longer used; the release is a no-op on a repeat.
		unsafe { sys::glowcap_managed_frame_release(&mut self.0) };
	}
}
