//! Per-session capability support and shared state: [`Caretaker`] and
//! [`SessionShared`]. [`Session`](crate::Session) is the application handle
//! over one `SessionShared`. The pump, host, trampoline, and gc modules borrow `SessionShared` directly.

use std::cell::{Cell, RefCell};
use std::rc::Rc;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

#[cfg(all(test, feature = "tcp"))]
use tokio::io::{AsyncRead, AsyncWrite};
use tokio::sync::Notify;

use crate::host::{HostShared, check_host};
use crate::sys::host as ffi;
use crate::trampoline::{
	InternalBehavior, ctx_free, current_turn_for, inside_callback, register_actor_cell, trampoline, turn_spawn,
};
use crate::{Argument, Error, Ref, Result, SendArena, sys};

mod retirement;

pub(crate) const READ_CHUNK: usize = sys::BINDING_STREAM_READ_CHUNK_BYTES;

/// Return the [`Error`] a stream carried as its I/O error's source unchanged.
/// Otherwise preserve a transport deadline as `TimedOut` and report any other
/// transport failure as `Io`. Keep the original diagnostic for display without
/// making consumers parse it to distinguish an unanswered close from another
/// I/O failure.
pub(crate) fn io_err(e: std::io::Error) -> Error {
	let e = match e.downcast::<Error>() {
		Ok(carried) => return carried,
		Err(e) => e,
	};
	let code = match e.kind() {
		std::io::ErrorKind::TimedOut => sys::ERR_TIMEOUT,
		_ => sys::ERR_IO,
	};
	Error::with_detail(code, e.to_string())
}

#[cfg(test)]
#[test]
fn transport_timeouts_keep_their_class_without_reading_the_message() {
	let timeout = io_err(std::io::Error::new(std::io::ErrorKind::TimedOut, "arbitrary detail"));
	assert_eq!(timeout.kind(), crate::ErrorKind::TimedOut);
	assert_eq!(timeout.message(), Some("arbitrary detail"));
	let other = io_err(std::io::Error::new(std::io::ErrorKind::BrokenPipe, "timed out"));
	assert_eq!(other.kind(), crate::ErrorKind::Io);
}

impl From<&Ref> for Argument {
	fn from(r: &Ref) -> Argument {
		Argument::Reference(r.clone())
	}
}

impl TryFrom<&Argument> for Ref {
	type Error = ();

	/// Lift a capability returned by a `send` back into a `Ref` you can send to.
	fn try_from(arg: &Argument) -> std::result::Result<Ref, ()> {
		match arg {
			Argument::Reference(reference) => Ok(reference.clone()),
			_ => Err(()),
		}
	}
}

/// A revocable caretaker over a capability (ADR-0016), returned by
/// [`crate::Session::caretaker`]. Hand [`proxy`](Caretaker::proxy) to a partner. Call
/// [`revoke`](Caretaker::revoke) to sever it, after which every call through the
/// proxy breaks with `Revoked`.
pub struct Caretaker {
	/// The capability to delegate. Forwards to the wrapped target until revoked.
	pub proxy: Ref,
	/// The revoke flag the proxy actor reads on every call, cleared here, read in
	/// the trampoline, the way Zig's `RevokeCell` is shared between handle and actor.
	live: Arc<AtomicBool>,
}

impl Caretaker {
	pub(crate) fn new(proxy: Ref, live: Arc<AtomicBool>) -> Self {
		Self { proxy, live }
	}

	/// Sever the proxy: subsequent calls through it break with `Revoked`.
	/// Idempotent. Clears the shared flag the proxy actor reads, so it takes effect
	/// with no round trip (a closed connection has already severed every proxy).
	pub fn revoke(&self) {
		self.live.store(false, Ordering::SeqCst);
	}
}

// Driver sessions never allocate channel halves, a writer lock or a pump.
// The wire owner is fixed when the host registers the session (ADR-0024).
enum Wire {
	Channel(Rc<ChannelWire>),
	#[cfg(not(target_arch = "wasm32"))]
	Loop(Rc<crate::driver_loop::LoopShared>),
}

pub(crate) struct ChannelWire {
	pub(crate) pressure_shutdown: bool,
	pub(crate) reader: RefCell<Option<crate::channel::Reader>>,
	pub(crate) writer: tokio::sync::Mutex<Option<crate::channel::Writer>>,
	close: RefCell<Option<Box<dyn crate::ChannelClose>>>,
	close_started: Cell<bool>,
	// The Host has taken the report that this channel is gone.
	pub(crate) close_reported: Cell<bool>,
	pub(crate) retiring: Cell<bool>,
	// The frames taken from the Host since the last completed flush. A write that
	// fails or is cancelled leaves them counted, which poisons subsequent writes.
	pub(crate) unwritten: Cell<u32>,
	pub(crate) outbound: crate::pump::writer::Outbound,
}

impl ChannelWire {
	/// After CLOSE the writer may still be draining the wire. A reader
	/// waiting on physical retirement would keep that writer waiting.
	pub(crate) fn input_ended(&self, session: &SessionShared) -> bool {
		session.released.get() || self.retiring.get() || session.close_delivered()
	}
}

/// The per-session state the handle, the serve task, and the host's action
/// drain share. Fields the [`crate::pump`] path reads are `pub(crate)`.
pub(crate) struct SessionShared {
	pub(crate) ptr: Cell<*mut ffi::GlowcapHostSession>,
	key: *mut ffi::GlowcapHostSession,
	pub(crate) host: Rc<HostShared>,
	wire: Wire,
	// Set the moment teardown begins (an application close, or the transport
	// reporting EOF), so the serve loop can tell a read cancelled by our own
	// close from a real fault.
	pub(crate) closing: Cell<bool>,
	pub(crate) released: Cell<bool>,
	// Whether the loop has been told to serve this session. Serving is
	// idempotent in the driver, so the first success settles it here and later
	// verbs skip re-crossing the FFI.
	pub(crate) served: Cell<bool>,
	pub(crate) release_pending: Cell<bool>,
	// Terminal result projected by the core-issued CLOSE action or FFI
	// SESSION_CLOSED event before the session handle is released.
	pub(crate) close_result: Cell<Option<i32>>,
	// Exact non-clean wire termination projected by SESSION_CLOSED. This stays
	// distinct from close_result: transport truth and close-driver status are
	// different failure channels.
	pub(crate) wire_failure: RefCell<Option<crate::Error>>,
	// The partner's op:abort, read before a release frees the handle that
	// holds it.
	pub(crate) partner_abort: RefCell<Option<crate::PartnerAbort>>,
	// The one detached driver behind explicit close. The runtime owns a spawned
	// task after its JoinHandle is dropped, but retaining the handle here makes
	// the shared operation and its one-driver invariant explicit.
	pub(crate) close_task: RefCell<Option<tokio::task::JoinHandle<()>>>,
	pub(crate) owner_handles: Cell<usize>,
	/// The Host adopted this dial independently of application handles. An
	/// implicit final-handle drop must not condemn it. Explicit close still can.
	pub(crate) host_retained: Cell<bool>,
	// Stops a parked read after the final pressure flush or on retirement.
	// Waiters for physical release must check `released` after each wake.
	pub(crate) closed: Notify,
	// The auto-started serve task's handle; `Session::serve` takes it.
	serving: Cell<Option<tokio::task::JoinHandle<Result<()>>>>,
}

impl SessionShared {
	// The stream shorthand exists for `session_tests`, so it carries that
	// module's own gate. Gated on `test` alone it was dead under any feature set
	// that compiles the tests without `tcp`, `--features iroh` is one the build
	// checks, and `dead_code = "deny"` turned that into a compile error rather
	// than a warning nobody read.
	#[cfg(all(test, feature = "tcp"))]
	pub(crate) fn new<S>(ptr: *mut ffi::GlowcapHostSession, host: Rc<HostShared>, stream: S) -> Rc<SessionShared>
	where
		S: AsyncRead + AsyncWrite + Unpin + 'static,
	{
		Self::new_channel(ptr, host, crate::Channel::stream(stream))
	}

	pub(crate) fn new_channel(
		ptr: *mut ffi::GlowcapHostSession,
		host: Rc<HostShared>,
		channel: crate::Channel,
	) -> Rc<SessionShared> {
		let crate::Channel {
			reader,
			writer,
			close,
			pressure_shutdown,
		} = channel;
		Self::register(
			ptr,
			host,
			Wire::Channel(Rc::new(ChannelWire {
				pressure_shutdown,
				reader: RefCell::new(Some(reader)),
				writer: tokio::sync::Mutex::new(Some(writer)),
				close: RefCell::new(close),
				close_started: Cell::new(false),
				close_reported: Cell::new(false),
				retiring: Cell::new(false),
				unwritten: Cell::new(0),
				outbound: crate::pump::writer::Outbound::new(),
			})),
		)
	}

	/// The loop-backed shell (ADR-0024): a real `GlowcapHostSession` the FFI
	/// loop minted (dial, accept, or an internal redeem), with no byte halves:
	/// the loop owns the wire, the pumping, and the release. Registered in the
	/// host's session directory like any other shell, so the loop's
	/// SESSION_CLOSED dispatch and `exporter_for` both find it.
	#[cfg(not(target_arch = "wasm32"))]
	pub(crate) fn new_loop(
		ptr: *mut ffi::GlowcapHostSession,
		host: Rc<HostShared>,
		loop_wire: Rc<crate::driver_loop::LoopShared>,
	) -> Rc<SessionShared> {
		Self::register(ptr, host, Wire::Loop(loop_wire))
	}

	fn register(ptr: *mut ffi::GlowcapHostSession, host: Rc<HostShared>, wire: Wire) -> Rc<Self> {
		let shared = Rc::new(SessionShared {
			ptr: Cell::new(ptr),
			key: ptr,
			host,
			wire,
			closing: Cell::new(false),
			released: Cell::new(false),
			served: Cell::new(false),
			release_pending: Cell::new(false),
			close_result: Cell::new(None),
			wire_failure: RefCell::new(None),
			partner_abort: RefCell::new(None),
			close_task: RefCell::new(None),
			owner_handles: Cell::new(0),
			host_retained: Cell::new(false),
			closed: Notify::new(),
			serving: Cell::new(None),
		});
		// Join the host's registry so a FLUSH action can find the transport and
		// a dialed exporter stays reachable for teardown.
		shared.host.register_session(shared.key, Rc::clone(&shared));
		shared
	}

	pub(crate) fn pump(&self) -> Result<&Rc<ChannelWire>> {
		self.channel()
			.ok_or_else(|| Error::with_detail(sys::ERR_INTERNAL, "the driver owns this session's wire".into()))
	}

	fn channel(&self) -> Option<&Rc<ChannelWire>> {
		match &self.wire {
			Wire::Channel(channel) => Some(channel),
			#[cfg(not(target_arch = "wasm32"))]
			Wire::Loop(_) => None,
		}
	}

	#[cfg(not(target_arch = "wasm32"))]
	pub(crate) fn loop_wire(&self) -> Option<&Rc<crate::driver_loop::LoopShared>> {
		match &self.wire {
			Wire::Loop(driver) => Some(driver),
			Wire::Channel(_) => None,
		}
	}

	pub(crate) fn raw_session(&self) -> *mut ffi::GlowcapHostSession {
		self.ptr.get()
	}

	/// Record custody held by the Host independently of application handles.
	/// Both byte-fed DIAL actions and loop-internal redeems cross this boundary.
	pub(crate) fn retain_by_host(&self) {
		self.host_retained.set(true);
	}

	pub(crate) fn closing(&self) -> bool {
		self.host.closing() || self.closing.get() || self.released.get()
	}

	pub(crate) fn guard_open(&self) -> Result<()> {
		self.host.guard_handle()?;
		if self.released.get() {
			Err(Error::with_detail(sys::ERR_CLOSED, "connection closed".to_string()))
		} else {
			Ok(())
		}
	}

	/// Resume loop-owned inbound once application setup is complete. A dialed
	/// session reaches this from its first wire verb. An accepted session may
	/// instead call `Session::serve` after publishing. Byte-fed sessions already
	/// own their reader task, so this is a no-op for them.
	pub(crate) fn attend_inbound(self: &Rc<Self>) -> Result<()> {
		if self.served.get() {
			return Ok(());
		}
		#[cfg(not(target_arch = "wasm32"))]
		if let Some(loop_) = self.loop_wire() {
			loop_.serve_session(self.raw_session())?;
		}
		self.served.set(true);
		Ok(())
	}

	pub(crate) fn session_open(&self) -> bool {
		!self.host.closing() && self.handshake_open()
	}

	pub(crate) fn handshake_open(&self) -> bool {
		!self.released.get()
			// SAFETY: `self.ptr` is this `SessionShared`'s `GlowcapHostSession` handle, owned by the Host and nulled
			// only by `commit_ffi_release`; the short-circuit on `released` above means a released session never
			// reaches the call, and the callee only reads the handle and returns a status.
			&& unsafe { ffi::glowcap_host_session_is_open(self.ptr.get()) } == 1
	}

	// ── The pump ────────────────────────────────────────────────────────────────

	// Spawn the inbound serve loop as its own task. Runs from establish, so a
	// connection pumps from birth: an accepted partner's traffic and a dialed
	// exporter's withdraw both arrive without an explicit `serve()` call.
	// A loop-backed session has no byte pump of its own, the driver loop
	// reads, feeds, and drains, so its serve task only awaits the session's
	// closure, keeping the completes-on-close contract.
	pub(crate) fn spawn_serve(self: &Rc<SessionShared>) {
		let shared = Rc::clone(self);
		#[cfg(not(target_arch = "wasm32"))]
		if self.loop_wire().is_some() {
			let handle = tokio::task::spawn_local(async move {
				let notified = shared.closed.notified();
				tokio::pin!(notified);
				notified.as_mut().enable();
				if !shared.released.get() {
					notified.await;
				}
				shared.terminal_result()
			});
			self.serving.set(Some(handle));
			return;
		}
		let handle = tokio::task::spawn_local(async move { crate::pump::serve_loop(shared).await });
		self.serving.set(Some(handle));
	}

	// ── Teardown ────────────────────────────────────────────────────────────────

	/// Close just this session, without touching the host's other sessions:
	/// stop the transport, tell the Host it is gone, then retire the host's
	/// entry and free the host handle (its still-parked far vows break inside
	/// the release), so no foreign call touches a freed session. A release
	/// asked for inside a callback, or one whose channel cannot start closing
	/// yet, is parked for the next drain, never dropped.
	pub(crate) fn close_transport(self: &Rc<SessionShared>) {
		self.closing.set(true);
		if let Some(channel) = self.channel() {
			channel.retiring.set(true);
			*channel.reader.borrow_mut() = None;
			if let Ok(mut writer) = channel.writer.try_lock() {
				*writer = None;
			}
		}
		self.closed.notify_waiters();
		if self.released.get() {
			return;
		}
		if inside_callback() {
			if !self.release_pending.replace(true) {
				crate::finalizer::park_session(Rc::clone(self));
			}
			return;
		}
		if self.finish_ffi_release().is_err() && !self.release_pending.replace(true) {
			crate::finalizer::park_session(Rc::clone(self));
			self.host.kick_committed();
		}
		// The release queued FAIL completions (and sibling withdraws may have
		// failed closed): route them now.
		self.host.kick_committed();
	}

	pub(crate) fn finish_ffi_release(self: &Rc<SessionShared>) -> Result<()> {
		if self.released.get() {
			self.release_pending.set(false);
			return Ok(());
		}
		// Whatever failed or ended first has reported already.
		self.report_transport_closed(sys::TRANSPORT_ABANDONED, None)?;
		if !self.retire_channel()? {
			return Ok(()); // the owned retirement task resumes this release
		}
		let ptr = self.ptr.get();
		if !ptr.is_null() {
			self.retain_partner_abort();
			self.host.release_ffi_session(ptr);
		}
		self.commit_ffi_release();
		Ok(())
	}

	/// Keep the partner abort before an owner release frees this handle. A
	/// failed read is the Host's failure and no session's, and never blocks the
	/// release.
	pub(crate) fn retain_partner_abort(&self) {
		let ptr = self.ptr.get();
		if self.released.get() || ptr.is_null() {
			return;
		}
		match crate::session::read_partner_abort(ptr) {
			Ok(abort) => *self.partner_abort.borrow_mut() = abort,
			Err(error) => self.host.report_host_failure("host.release", &error),
		}
	}

	/// Commit wrapper retirement after its FFI owner has released either this
	/// handle or the whole loop. No FFI call may follow this transition.
	pub(crate) fn commit_ffi_release(&self) {
		if self.released.replace(true) {
			self.release_pending.set(false);
			return;
		}
		self.release_pending.set(false);
		self.host.unregister_session(self.key);
		self.ptr.set(core::ptr::null_mut());
		self.closed.notify_waiters();
	}

	pub(crate) fn record_close_result(&self, result: i32) {
		self.close_result.set(Some(result));
	}

	/// The core already ended this session. Reading is over, and the writer
	/// closes the transport after its final drain.
	pub(crate) fn close_delivered(&self) -> bool {
		self.close_result.get().is_some()
	}

	/// Whether the core has ended this session, delivered or not.
	pub(crate) fn ended(&self) -> Result<bool> {
		let mut lifecycle = 0;
		// SAFETY: the callers checked that `released` is false with no await since, so `self.ptr` is this session's
		// live handle, and `lifecycle` is a local out-parameter the callee writes.
		let rc = unsafe { ffi::glowcap_host_session_lifecycle_state(self.ptr.get(), &mut lifecycle) };
		if rc != sys::OK && rc != sys::ERR_TIMEOUT {
			check_host(rc)?;
		}
		Ok(crate::failure::lifecycle_is_closed(lifecycle)? || lifecycle == sys::LIFECYCLE_TERMINATING)
	}

	/// Called after a failed drain. A session that ended waits for the drain
	/// that delivers its CLOSE no longer than a transport may take to close.
	pub(crate) fn bound_undelivered_close(self: &Rc<Self>) {
		let Some(channel) = self.channel() else { return };
		if channel.input_ended(self) {
			return;
		}
		// The read fails only for a handle this thread does not own, and such a
		// session has no close to bound here.
		if !self.ended().unwrap_or(false) || !channel.outbound.close_time_left().is_zero() {
			return;
		}
		let late = self.missed_close_deadline("the Host could not deliver the session's close before its deadline");
		self.fail_write(late);
		self.host.note_close_activity();
	}

	/// The failure of a close that missed its deadline. The caller records it
	/// on the session.
	pub(crate) fn missed_close_deadline(&self, detail: &str) -> crate::Error {
		let late = crate::Error::with_detail(sys::ERR_TIMEOUT, detail.to_string());
		// A Host close has no session close to raise this for it.
		if self.host.closing() {
			self.host.record_retirement_failure(late.clone());
		}
		late
	}

	pub(crate) fn record_wire_failure(&self, failure: crate::Error) {
		if self.wire_failure.borrow().is_none() {
			self.record_wire_consequence(failure);
		}
	}

	/// Record one new I/O consequence at its effect owner. Re-observation of
	/// the terminal result uses `record_wire_failure` instead.
	pub(crate) fn record_wire_consequence(&self, failure: crate::Error) {
		let mut retained = self.wire_failure.borrow_mut();
		*retained = Some(match retained.take() {
			Some(primary) => primary.with_secondary(failure),
			None => failure,
		});
	}

	pub(crate) fn terminal_result(&self) -> crate::Result<()> {
		if let Some(failure) = self.wire_failure.borrow().clone() {
			return Err(failure);
		}
		crate::session::session_close_result(self.close_result.get().unwrap_or(sys::OK))
	}

	/// Take the serve task's handle (the `Session::serve` future awaits it).
	pub(crate) fn take_serving(&self) -> Option<tokio::task::JoinHandle<Result<()>>> {
		self.serving.take()
	}

	// ── Hosting ─────────────────────────────────────────────────────────────────

	// Register `behavior` as a hosted object of this Host: inside any turn on
	// the same Host through the turn-time spawn (the captured Session may already
	// be closed), else through this Session's top-level spawn. The returned
	// `Ref` owns the actor's local root, whichever verb asked for the actor.
	pub(crate) fn spawn_actor(self: &Rc<SessionShared>, behavior: InternalBehavior) -> Result<Ref> {
		let turn = current_turn_for(&self.host);
		if turn.is_none() {
			self.guard_open()?;
			crate::gc::release_parked(&self.host);
		}
		let cell = self.host.actor_cell(behavior);
		let id = match turn {
			Some(turn) => turn_spawn(turn, cell)?,
			None => {
				let mut reference = sys::GlowcapReference { id: 0 };
				// SAFETY: `cell` is the fresh unregistered `ActorCell` that `HostShared::actor_cell` boxed, so nothing
				// else holds it; the closure makes the one `glowcap_host_session_spawn` call on `self.ptr`, the live
				// session handle owned by this `SessionShared` (guarded open above), and the host's single thread runs
				// no other access to the cell during it. `trampoline` and `ctx_free` are the binding's callbacks for an
				// `ActorCell`, and `reference` is a local out-parameter the callee writes.
				unsafe {
					register_actor_cell(
						cell,
						|| {
							ffi::glowcap_host_session_spawn(
								self.ptr.get(),
								trampoline,
								cell as *mut core::ffi::c_void,
								ctx_free,
								&mut reference,
							)
						},
						|code| code == sys::OK,
					)?;
				}
				reference.id
			}
		};
		Ok(Ref::owned(&self.host, id))
	}

	pub(crate) fn publish_actor(self: &Rc<SessionShared>, name: &str, behavior: InternalBehavior) -> Result<Ref> {
		self.guard_open()?;
		crate::gc::release_parked(&self.host);
		let cell = self.host.actor_cell(behavior);
		let mut reference = sys::GlowcapReference { id: 0 };
		// SAFETY: as `spawn_actor` above, with `glowcap_host_session_publish`; `name` is a `&str` borrowed for the
		// whole call, and `reference` is the local out-parameter the callee writes.
		unsafe {
			register_actor_cell(
				cell,
				|| {
					ffi::glowcap_host_session_publish(
						self.ptr.get(),
						name.as_ptr(),
						name.len(),
						trampoline,
						cell as *mut core::ffi::c_void,
						ctx_free,
						&mut reference,
					)
				},
				|code| code == sys::OK,
			)?;
		}
		Ok(Ref::owned(&self.host, reference.id))
	}

	// ── The verbs' shared plumbing ─────────────────────────────────────────────

	/// The Host routes every target, including locally hosted actors.
	pub(crate) fn tell(self: &Rc<SessionShared>, target: &Ref, verb: Option<&str>, args: &[Argument]) -> Result<()> {
		self.guard_open()?;
		crate::gc::release_parked(&self.host);
		self.host.schedule_kick()?;
		self.attend_inbound()?;
		let wire = target.to_sys()?;
		let mut arena = SendArena::for_host(&self.host);
		let (args_ptr, args_len) = arena.build(args)?;
		// SAFETY: `self.ptr` is this `SessionShared`'s live session handle (guarded open above); `wire` is a local
		// `GlowcapReference` borrowed for the call, `verb` is a `&str` borrowed for the call, and `args_ptr`/`args_len`
		// come from `arena`, a live local `SendArena` that outlives the call; the header says the host copies what it
		// queues.
		check_host(unsafe {
			ffi::glowcap_host_session_tell(
				self.ptr.get(),
				&wire,
				verb.map_or(core::ptr::null(), str::as_ptr),
				verb.map_or(0, str::len),
				args_ptr,
				args_len,
			)
		})?;
		Ok(())
	}
}
