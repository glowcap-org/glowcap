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

use std::{io, rc::Rc};

use crate::channel::Reader;
use crate::host::check_host;
use crate::session_shared::{ChannelWire, SessionShared, io_err};
use crate::sys::host as ffi;
use crate::{AbortDomain, AbortInfo, Error, Result, sys};

pub(crate) mod pressure_close;
pub(crate) mod writer;

/// Return the one read half on exit or cancellation. In particular a CLOSE
/// lets the writer claim it after the serve task stops polling it.
struct ReaderLease<'a> {
	reader: Option<Reader>,
	channel: &'a ChannelWire,
}
impl<'a> ReaderLease<'a> {
	fn take(channel: &'a ChannelWire) -> Result<Self> {
		let reader = channel.reader.borrow_mut().take().ok_or_else(|| {
			Error::with_detail(sys::ERR_INTERNAL, "the connection's read half is already taken".into())
		})?;
		Ok(Self {
			reader: Some(reader),
			channel,
		})
	}

	async fn read(&mut self) -> io::Result<Option<&[u8]>> {
		match self.reader.as_mut() {
			Some(reader) => reader.read().await,
			None => Err(io::Error::other("the channel's read lease has ended")),
		}
	}
}
impl Drop for ReaderLease<'_> {
	fn drop(&mut self) {
		if !self.channel.retiring.get() {
			*self.channel.reader.borrow_mut() = self.reader.take();
			self.channel.outbound.progress.notify_waiters();
		}
	}
}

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
	shared.host.drive().await;
	handshake_live(shared, retained_dial)?;
	let channel = shared.pump()?;
	let mut reader = ReaderLease::take(channel)?;
	while !shared.handshake_open() {
		handshake_live(shared, retained_dial)?;
		let read = tokio::select! {
			biased;
			() = shared.closed.notified() => return handshake_live(shared, retained_dial),
			read = reader.read() => read,
		};
		let (end, error) = match read {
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

#[cfg(any(test, feature = "async"))]
pub(crate) fn handshake_live(shared: &SessionShared, retained_dial: bool) -> Result<()> {
	// FLUSH failures are session-scoped: the Host action drain retains them and
	// keeps other sessions progressing. Observe that outcome before claiming a
	// read half that retirement may already have released.
	shared.terminal_result()?;
	let closed = shared.pump()?.input_ended(shared);
	let closing = if !closed && retained_dial && shared.host.closing() {
		// FINISH seals new work but preserves the ticket that owns this
		// handshake. The core session state changes when cancellation wins.
		shared.ended()?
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
	let mut reader = ReaderLease::take(channel)?;
	let outcome: Result<()> = async {
		resume_feed(&shared).await?;
		loop {
			if channel.input_ended(&shared) {
				return Ok(());
			}
			tokio::select! {
				biased;
				() = shared.closed.notified() => return Ok(()),
				read = reader.read() => {
					match read {
						Ok(None) => return writer::write_remaining(&shared).await, // clean EOF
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
							shared.host.drive().await;
							return shared.terminal_result();
						}
					}
				}
			}
		}
	}
	.await;
	// After CLOSE the writer owns retirement. Otherwise report the wire
	// loss here so the core can settle the remaining calls.
	if !channel.input_ended(&shared) {
		match outcome {
			// A refused feed recorded its own failure. Any other error is a write
			// that could not finish.
			Err(error) if shared.wire_failure.borrow().is_none() => shared.fail_write(error),
			_ => shared.close_transport(),
		}
		// Route the broken calls' FAIL completions before `serve` returns.
		shared.host.drive().await;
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
	give_input(shared, |session| {
		// SAFETY: `give_input` passes this session's live handle. `chunk` is a borrowed slice, passed as null when
		// empty, whose pointer and length stay live for the call, and the callee buffers any unconsumed tail itself.
		unsafe {
			ffi::glowcap_host_session_feed_packet(
				session,
				if chunk.is_empty() {
					std::ptr::null()
				} else {
					chunk.as_ptr()
				},
				chunk.len(),
			)
		}
	})
	.await
}

/// Resume input the Host retained: frames held behind the handshake open, or
/// input held while the session sat at its outbound high-water mark (a
/// would-block waits for outbound room and retries).
async fn resume_feed(shared: &Rc<SessionShared>) -> Result<()> {
	give_input(shared, |session| {
		// SAFETY: `give_input` passes this session's live handle, and the call takes no other argument.
		unsafe { ffi::glowcap_host_session_resume_feed(session) }
	})
	.await
}

/// Retry the same input while the core refuses it. Once CLOSE arrives the
/// writer owns retirement and can be waiting for this reader to return.
async fn give_input(shared: &Rc<SessionShared>, call: impl Fn(*mut ffi::GlowcapHostSession) -> i32) -> Result<()> {
	let channel = shared.pump()?;
	loop {
		if channel.input_ended(shared) {
			return Ok(());
		}
		let rc = call(shared.ptr.get());
		// Capture refusals before the drain can overwrite their diagnostic.
		// Backpressure needs only a writer wake, with no error-slot reads.
		let refusal = match rc {
			sys::OK | sys::WOULD_BLOCK => None,
			_ => Some(crate::host::host_refusal(rc, "feeding input")),
		};
		crate::finalizer::drain();
		// Fed bytes can advance close-relevant state (a partner's finish
		// acknowledgment, a settle) even when the drain below finds nothing
		// queued, so every feed wakes the parked close drivers itself.
		shared.host.note_close_activity();
		if let Some(refused) = refusal {
			feed_refused(shared, refused).await?;
		} else if rc == sys::WOULD_BLOCK {
			await_outbound_room(shared).await?;
		} else {
			break;
		}
	}
	shared.host.drive().await;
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

/// Act on a refused feed. Returns `Ok` when the core took nothing for want of
/// memory and the caller should ask again, at the Host's next tick. Any other
/// refusal ends the reading and closes the transport, and what the session
/// ended with is returned. That is no failure when the input arrived after the
/// session ended, and the input is dropped. The shared action drain runs first,
/// so the projected op:abort (and any CLOSE/FAIL queued with it) leave through
/// the same spine as a steady FLUSH: not a private output-drain path.
pub(crate) async fn feed_refused(shared: &Rc<SessionShared>, refused: Error) -> Result<()> {
	let action = sys::pump_refusal(refused.code(), false);
	if refusal(shared, refused, action).await?.is_none() {
		return Ok(());
	}
	let time_left = shared.pump()?.outbound.close_time_left();
	let written = async {
		drained(shared).await;
		match writer::request_flush(shared) {
			// A writer that fails here has recorded why.
			Ok(covering) => drop(writer::written(shared, covering).await),
			Err(error) => shared.fail_write(error),
		}
	};
	// The Host has not ended a session whose input it refused as misuse, so
	// only this bounds the wait for a partner that reads nothing.
	if crate::execution::timeout(time_left, written).await.is_err() {
		let late = "the session's last frames were not written before the close deadline";
		shared.fail_write(shared.missed_close_deadline(late));
	}
	// A delivered CLOSE leaves its final write and physical close to the
	// writer, including the pressure abort's bounded read retirement.
	if !shared.close_delivered() {
		shared.close_transport();
	}
	// Route the broken calls' FAIL completions before `serve` returns.
	shared.host.drive().await;
	shared.terminal_result()
}

/// A recorded abort owns the outcome. Otherwise apply the shared refusal
/// rule. None permits another attempt without consuming the input or frame.
async fn refusal(shared: &Rc<SessionShared>, refused: Error, action: sys::PumpRefusal) -> Result<Option<Error>> {
	match (action, last_abort(shared)) {
		(sys::PumpRefusal::Memory, Ok(None)) => return await_memory(shared).await.map(|()| None),
		(sys::PumpRefusal::Recheck, Ok(None)) => return Ok(None),
		(sys::PumpRefusal::Misuse, Ok(None)) => shared.record_wire_failure(refused.clone()),
		(_, Ok(_)) => {}
		(_, Err(unread)) => shared.record_wire_failure(unread),
	}
	Ok(Some(refused))
}

/// Wait for the Host's next tick, to ask again for what it had no memory for.
/// Fails when the transport closes first.
async fn await_memory(shared: &SessionShared) -> Result<()> {
	// A refused feed or take can start a wait shorter than the retry tick.
	shared.host.measure_memory_wait();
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
	// The sole writer normally owns this pass immediately. Keep the
	// cooperative yield point even when the lock needs no waiter.
	tokio::task::consume_budget().await;
	let guard = match channel.writer.try_lock() {
		Ok(guard) => guard,
		Err(_) => channel.writer.lock().await,
	};
	if channel.unwritten.get() != 0 {
		return Err(Error::from_code(sys::ERR_CLOSED));
	}
	let mut rechecked = false;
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
			let mut action = sys::pump_refusal(rc, true);
			if action == sys::PumpRefusal::Recheck {
				if rechecked {
					action = sys::PumpRefusal::Misuse;
				}
				rechecked = true;
			}
			let failure = tokio::select! {
				biased;
				result = refusal(shared, refused, action) => result?,
				() = channel.outbound.wanted.notified() => None,
			};
			if let Some(failure) = failure {
				shared.close_transport();
				return Err(failure);
			}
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
