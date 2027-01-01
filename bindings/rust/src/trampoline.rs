//! The behavior trampoline: the ONE FFI callback in the whole binding
//! (plus its ctx-free sibling). Every hosted object, a
//! [`Session::spawn`](crate::Session::spawn) /
//! [`publish`](crate::Session::publish) actor, a caretaker or attenuator
//! proxy, a Host publication, shares a single process-lifetime
//! `GlowcapHostBehavior` whose ctx is a [`Box<ActorCell>`] raw pointer.
//! `GlowcapHostCtxFree` re-boxes and drops it exactly once when the Host tears
//! the retired object down, so there is no callback index and
//! no leak. Settlements never cross the C boundary as callbacks. They ride the
//! action queue (SETTLE/FAIL, `crate::host`).
//!
//! Reply discipline: the vat reads `out_reply`'s payload after the
//! trampoline returns, so the marshalled reply and its owning value are
//! retained in the module's one keep slot until the next reply on this
//! thread replaces it, which happens inside a later callback, so the reply
//! outlives the library call that ran this one. A panic must NEVER
//! cross the extern "C" frame (that is undefined behavior), so the body runs
//! under `catch_unwind` and every failure, a panicking behavior, an
//! attenuator's `Attenuated`, a revoked caretaker's `Revoked`, an
//! unknown-method error, crosses as `glowcap_host_turn_break` carrying the
//! behavior's own words. A bare non-OK return would flatten them into a
//! generic reason. A [`TurnOutcome::Forward`] maps onto
//! `glowcap_host_turn_forward` (the caretaker/attenuator primitive): a target
//! hosted by the same Host composes in process, a far target defers the
//! answer onto the forwarded send's vow.

use std::cell::{Cell, RefCell};
use std::collections::HashSet;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::rc::{Rc, Weak};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use crate::host::host_last_error;
use crate::session_shared::{Caretaker, SessionShared};
use crate::sys::host as ffi;
use crate::value::{Projection, decode_arguments};
use crate::{Argument, Error, Ref, Result, SendArena, sys};

mod registration;
pub(crate) use registration::register_actor_cell;

/// What one turn of a hosted behavior produced: a plain reply value, a
/// tail-forward of the answer to another reference (ADR-0016), or a broken
/// answer carrying the behavior's own diagnostic.
pub(crate) enum TurnOutcome {
	Value(Argument),
	Forward {
		target: Ref,
		verb: Option<String>,
		args: Vec<Argument>,
	},
	Break(String),
}

/// The internal behavior shape the trampoline runs. The public
/// [`Behavior`](crate::Behavior) (`Result<Argument, String>`) wraps into this.
/// The caretaker/attenuator proxies mint forwarding outcomes directly.
pub(crate) type InternalBehavior = Box<dyn FnMut(Option<&str>, &[Argument]) -> TurnOutcome>;

/// Wrap a public behavior into the internal outcome shape: `Ok` replies,
/// `Err(reason)` breaks the answer with the behavior's words.
pub(crate) fn outcome_behavior(
	mut behavior: impl FnMut(Option<&str>, &[Argument]) -> std::result::Result<Argument, String> + 'static,
) -> InternalBehavior {
	Box::new(move |verb, args| match behavior(verb, args) {
		Ok(value) => TurnOutcome::Value(value),
		Err(reason) => TurnOutcome::Break(reason),
	})
}

/// ADR-0016 caretaker: spawn a proxy that forwards to `target` until revoke,
/// then breaks every call `Revoked`.
pub(crate) fn caretaker_proxy(shared: &Rc<SessionShared>, target: &Ref) -> Result<Caretaker> {
	let live = Arc::new(AtomicBool::new(true));
	let flag = Arc::clone(&live);
	let target = target.clone();
	let behavior: InternalBehavior = Box::new(move |verb, args| {
		if !flag.load(Ordering::SeqCst) {
			TurnOutcome::Break("Revoked".to_string())
		} else {
			TurnOutcome::Forward {
				target: target.clone(),
				verb: verb.map(str::to_string),
				args: args.to_vec(),
			}
		}
	});
	Ok(Caretaker::new(shared.spawn_actor(behavior)?, live))
}

/// ADR-0016 attenuator: spawn a proxy that forwards only allow-listed verbs
/// and breaks every other call `Attenuated`.
pub(crate) fn attenuate_proxy(shared: &Rc<SessionShared>, target: &Ref, verbs: &[&str]) -> Result<Ref> {
	let allowed: HashSet<String> = verbs.iter().map(|verb| verb.to_string()).collect();
	let target = target.clone();
	let behavior: InternalBehavior = Box::new(move |verb, args| {
		if !verb.is_some_and(|method| allowed.contains(method)) {
			TurnOutcome::Break("Attenuated".to_string())
		} else {
			TurnOutcome::Forward {
				target: target.clone(),
				verb: verb.map(str::to_string),
				args: args.to_vec(),
			}
		}
	});
	shared.spawn_actor(behavior)
}

/// One hosted object's behavior. Its identity and lifetime live
/// on the registered Host. FFI turn metadata identifies the delivering Port.
/// Owned by the Host row: `ctx = Box::into_raw`, freed exactly once by
/// [`ctx_free`] when the Host tears the object down.
pub(crate) struct ActorCell {
	pub(crate) behavior: RefCell<InternalBehavior>,
	// Registration supplies the Host a turn runs on, whichever call into the
	// Host invoked the callback. It is weak, because the Host's FFI actor owns
	// this cell.
	pub(crate) host: Weak<crate::host::HostShared>,
	pub(crate) context: Rc<crate::ContextInner>,
	pub(crate) diagnostic_id: u64,
	// One pointer, no additional allocation. Non-null only during the
	// synchronous registration call; ctx_free acknowledges actual retirement.
	pub(crate) registration: Cell<*const Cell<bool>>,
}

// The session that delivered `turn`, or None for one without an application
// wrapper.
fn turn_session(
	host: &crate::host::HostShared,
	turn: *mut ffi::GlowcapHostTurn,
) -> crate::Result<Option<Rc<SessionShared>>> {
	let mut ptr = core::ptr::null_mut();
	// SAFETY: `turn` is the `GlowcapHostTurn` of the behavior callback running on this thread, from `CURRENT_TURN` or
	// the trampoline's own argument, live until that callback returns; `ptr` is a local out-parameter the callee fills
	// with a session handle owned by the Host, which `session_for_ptr` only looks up.
	crate::host::check_host(unsafe { ffi::glowcap_host_turn_session(turn, &mut ptr) })?;
	Ok(host.session_for_ptr(ptr))
}

// The turn context while a hosted object's trampoline runs: the opaque
// `GlowcapHostTurn*` and the Host its actor is registered on, or None outside
// any turn. `Session::spawn` reads it to
// pick the turn-time spawn over the top-level one (which the host refuses
// inside a callback); the action drain reads it to defer to the enclosing
// verb's unwind. A plain thread-local is enough: behaviors are synchronous, so
// no task switch can happen between the set and the read.
thread_local! {
	static CURRENT_TURN: RefCell<Option<Turn>> = const { RefCell::new(None) };
}

struct Turn {
	turn: *mut ffi::GlowcapHostTurn,
	host: Rc<crate::host::HostShared>,
}

/// The current turn pointer when its actor is registered on `host`, else `None`.
pub(crate) fn current_turn_for(host: &Rc<crate::host::HostShared>) -> Option<*mut ffi::GlowcapHostTurn> {
	CURRENT_TURN.with_borrow(|current| {
		current
			.as_ref()
			.filter(|current| Rc::ptr_eq(&current.host, host))
			.map(|current| current.turn)
	})
}

/// The actual session delivering the current behavior, as a non-owning view.
/// Read this during the synchronous callback and retain the returned view for
/// later replies. Dropping it does not close the Host's shared connection.
/// Outside a callback, or for an internal route without an application session
/// wrapper, this returns None. Local turns can carry an explicit session too:
/// this projects turn context, not proof that a message arrived over the wire.
/// It never substitutes the session that originally published the actor.
pub fn current_session() -> Result<Option<crate::Session>> {
	CURRENT_TURN.with_borrow(|current| match current {
		Some(current) => Ok(turn_session(&current.host, current.turn)?.map(crate::Session::view)),
		None => Ok(None),
	})
}

/// Whether an FFI Host callback is running. Local and remote calls share
/// the same turn latch. Teardown and action pumping wait for its unwind.
pub(crate) fn inside_turn() -> bool {
	CURRENT_TURN.with_borrow(Option::is_some)
}

thread_local! {
	static OBSERVING: Cell<bool> = const { Cell::new(false) };
}

/// Whether the Host is running a callback, a behavior or any other. It refuses
/// to release a vow or a session there.
pub(crate) fn inside_callback() -> bool {
	OBSERVING.get() || inside_turn()
}

/// Marks a callback that is no turn, which can still run application code.
pub(crate) struct CallbackGuard(bool);

impl CallbackGuard {
	pub(crate) fn enter() -> Self {
		Self(OBSERVING.replace(true))
	}
}

impl Drop for CallbackGuard {
	fn drop(&mut self) {
		OBSERVING.set(self.0);
	}
}

// Sets the turn context for one callback and restores the previous one on
// every exit path, unwinds included, so a panic can never leave a stale turn.
struct TurnGuard {
	prev: Option<Turn>,
}

impl TurnGuard {
	fn enter(turn: *mut ffi::GlowcapHostTurn, host: &Rc<crate::host::HostShared>) -> TurnGuard {
		let current = Turn {
			turn,
			host: Rc::clone(host),
		};
		TurnGuard {
			prev: CURRENT_TURN.replace(Some(current)),
		}
	}
}

impl Drop for TurnGuard {
	fn drop(&mut self) {
		CURRENT_TURN.set(self.prev.take());
	}
}

// The most recent reply's owning value and its marshalled C tree's child
// arrays, retained across the trampoline's return so the host's read of the
// reply sees live memory. One slot suffices: the host reads a reply before it
// enters another behavior, and only a later reply overwrites this slot. The
// `Argument`'s heap payloads are address-stable when the value moves into the
// slot, so the pointers taken before the move stay valid.
thread_local! {
	static LAST_REPLY_KEEP: RefCell<Option<(Argument, SendArena)>> = const { RefCell::new(None) };
}

// Break this turn's answer with the actor's own diagnostic and return the code
// the trampoline hands back (OK: the break already settled the answer).
fn turn_break(turn: *mut ffi::GlowcapHostTurn, message: &str) -> i32 {
	// SAFETY: `turn` is the `GlowcapHostTurn` the host passed to the running behavior callback, live until the callback
	// returns; `message` borrows the caller's `&str` for the call, and the callee copies it.
	let rc = unsafe { ffi::glowcap_host_turn_break(turn, message.as_ptr(), message.len()) };
	if rc == sys::OK { sys::OK } else { rc }
}

// Resolve a behavior's outcome into the turn's answer: a plain value marshals
// into the reply slot; every `Forward` uses the Host's turn-forward; a `Break` settles
// the answer broken with the behavior's own words.
fn settle_reply(turn: *mut ffi::GlowcapHostTurn, outcome: TurnOutcome, out_reply: *mut sys::GlowcapArgument) -> i32 {
	match outcome {
		TurnOutcome::Break(message) => turn_break(turn, &message),
		TurnOutcome::Forward { target, verb, args } => {
			// The host forwards: the real answer rides the forwarded send's vow
			// and out_reply gets a void placeholder. The arena and args stay
			// pinned until the call returns.
			let wire = match target.to_sys() {
				Ok(wire) => wire,
				Err(error) => return turn_break(turn, &error.to_string()),
			};
			let mut arena = SendArena::default();
			let (args_ptr, args_len) = match arena.build(&args) {
				Ok(built) => built,
				Err(error) => {
					return turn_break(turn, error.message().unwrap_or("forward arguments failed to marshal"));
				}
			};
			// SAFETY: `turn` is the `GlowcapHostTurn` the host passed to the running behavior callback, live until the
			// callback returns; `wire` is a local `GlowcapReference` from `target.to_sys()`, `verb` borrows the owned
			// `verb` of the outcome, and `args_ptr` and `args_len` come from the local `arena`, which borrows `args`
			// and outlives the call; `out_reply` is the reply slot the host passed to this callback.
			let rc = unsafe {
				ffi::glowcap_host_turn_forward(
					turn,
					&wire,
					verb.as_deref().map_or(core::ptr::null(), str::as_ptr),
					verb.as_deref().map_or(0, str::len),
					args_ptr,
					args_len,
					out_reply,
				)
			};
			if rc != sys::OK {
				let reason = host_last_error().unwrap_or_else(|| "forward refused".to_string());
				return turn_break(turn, &reason);
			}
			sys::OK
		}
		TurnOutcome::Value(value) => {
			// The keep slot pins the reply's owning value and the marshalled
			// tree's child arrays across the return; the host reads the
			// payload after the trampoline returns.
			let mut arena = SendArena::default();
			let c = match arena.one(&value) {
				Ok(c) => c,
				Err(crate::send_arena::ProjectionError::TooDeep) => {
					// Zig ignores unused replies and rolls back a turn that needs this value.
					// SAFETY: the Host initialized the output slot and lends it for this callback.
					unsafe { (*out_reply).kind = crate::abi_constants_gen::HOST_REPLY_TOO_DEEP };
					return sys::OK;
				}
				Err(crate::send_arena::ProjectionError::Refused(_)) => {
					return turn_break(turn, "reply failed to marshal");
				}
			};
			// SAFETY: `out_reply` is the reply slot the host passed to the running behavior callback, valid for one
			// write of a `GlowcapArgument` until the callback returns; `c`'s child pointers borrow `value` and `arena`,
			// which the keep slot below retains until the host has copied the reply.
			unsafe { *out_reply = c };
			LAST_REPLY_KEEP.with(|keep| *keep.borrow_mut() = Some((value, arena)));
			sys::OK
		}
	}
}

// The shared trampoline body: decode the deliver, run the cell's behavior
// under the turn context, and settle the reply.
unsafe fn trampoline_body(
	ctx: *mut core::ffi::c_void,
	turn: *mut ffi::GlowcapHostTurn,
	verb: *const u8,
	verb_len: usize,
	args: *const sys::GlowcapArgument,
	args_len: usize,
	out_reply: *mut sys::GlowcapArgument,
) -> i32 {
	if ctx.is_null() {
		return turn_break(turn, "no such hosted object");
	}
	// SAFETY: `ctx` is the `ActorCell` pointer registration handed the host,
	// and `ctx_free` is the only thing that reclaims it: the host does not
	// deliver to an object it has freed.
	let cell = unsafe { &*(ctx as *const ActorCell) };
	let Some(host) = cell.host.upgrade() else {
		return turn_break(turn, "hosted object owner is closed");
	};
	// A null pointer is direct invocation; a non-null zero-length view is
	// the empty selector. UTF-8 borrows the callback storage when valid.
	let verb = if verb.is_null() {
		None
	} else {
		// SAFETY: the Host lends this non-null slice for the whole callback,
		// including when its length is zero.
		Some(String::from_utf8_lossy(unsafe {
			core::slice::from_raw_parts(verb, verb_len)
		}))
	};
	// A turn without an application Session always transfers owned
	// occurrences. Only manual mode needs to look up the Session.
	let projection = if args_len == 0 || host.release_on_drop() {
		Projection::Owned(&host)
	} else {
		match turn_session(&host, turn) {
			Ok(Some(_)) => Projection::Manual,
			Ok(None) => Projection::Owned(&host),
			Err(error) => return turn_break(turn, &error.to_string()),
		}
	};
	// SAFETY: the Host lends the entire argument tree for this callback.
	let args = match unsafe { decode_arguments(args, args_len, projection) } {
		Ok(args) => args,
		Err(error) => return turn_break(turn, &error.to_string()),
	};
	let _guard = TurnGuard::enter(turn, &host);
	let outcome = (cell.behavior.borrow_mut())(verb.as_deref(), &args);
	settle_reply(turn, outcome, out_reply)
}

/// The one shared `GlowcapHostBehavior` in the process. A panic in the
/// behavior (or anywhere in the body) is caught here, never unwound across
/// the C frame, and settles the answer broken with the panic's own message.
pub(crate) unsafe extern "C" fn trampoline(
	ctx: *mut core::ffi::c_void,
	turn: *mut ffi::GlowcapHostTurn,
	verb: *const u8,
	verb_len: usize,
	args: *const sys::GlowcapArgument,
	args_len: usize,
	out_reply: *mut sys::GlowcapArgument,
) -> i32 {
	match catch_unwind(AssertUnwindSafe(|| {
		// SAFETY: this is the host's own call, so every pointer it passed is
		// live for the callback; the body's contract is this signature's.
		unsafe { trampoline_body(ctx, turn, verb, verb_len, args, args_len, out_reply) }
	})) {
		Ok(code) => code,
		Err(payload) => {
			// A panic may not cross the C frame. If even projecting its break
			// panics, return an explicit internal refusal; reporting OK would tell
			// the host a reply was committed when none was.
			let message = crate::panic_message(payload.as_ref());
			catch_unwind(AssertUnwindSafe(|| turn_break(turn, &message))).unwrap_or(sys::ERR_INTERNAL)
		}
	}
}

/// The ctx-free sibling: re-box and drop the [`ActorCell`] the registration
/// handed the host. Runs once when the FFI Vat reclaims the retired actor
/// or the Host closes. It calls no `glowcap_host_*` function, and a
/// panicking drop is swallowed rather than unwound across the C frame.
pub(crate) unsafe extern "C" fn ctx_free(ctx: *mut core::ffi::c_void) {
	if ctx.is_null() {
		return;
	}
	// SAFETY: the host calls this once, with the pointer registration leaked to
	// it, and never delivers to the object again.
	let cell = unsafe { Box::from_raw(ctx as *mut ActorCell) };
	let receipt = cell.registration.get();
	if !receipt.is_null() {
		// SAFETY: a non-null receipt outlives the cell that points at it, so
		// the registration can learn the host let go.
		unsafe { (*receipt).set(true) };
	}
	let context = Rc::clone(&cell.context);
	let diagnostic_id = cell.diagnostic_id;
	let _callback = CallbackGuard::enter();
	if let Err(error) = drop_actor_cell(cell) {
		context.report_failure(
			crate::FailureLayer::Binding,
			crate::FailureScope::Host,
			diagnostic_id,
			0,
			"actor-cell.drop",
			&error,
		);
	}
}

fn drop_actor_cell(cell: Box<ActorCell>) -> Result<()> {
	catch_unwind(AssertUnwindSafe(|| drop(cell)))
		.map_err(|payload| Error::with_detail(sys::ERR_INTERNAL, crate::panic_message(payload.as_ref())))
}

/// Spawn a hosted object from INSIDE a turn: the turn-time form the host
/// allows where the top-level spawn is refused. Returns its opaque Host id. On
/// a refusal that left ctx ours the cell is
/// reclaimed.
pub(crate) fn turn_spawn(turn: *mut ffi::GlowcapHostTurn, cell: *mut ActorCell) -> Result<u64> {
	let mut reference = sys::GlowcapReference { id: 0 };
	// SAFETY: `cell` is the fresh unregistered `ActorCell` its caller boxed, so nothing else holds it; the closure
	// makes the one `glowcap_host_turn_spawn` call, and the host's single thread runs no other access to the cell
	// during it. `turn` is the `GlowcapHostTurn` of the running behavior callback, live until it returns, `trampoline`
	// and `ctx_free` are the binding's callbacks for an `ActorCell`, and `reference` is a local out-parameter the
	// callee writes.
	unsafe {
		register_actor_cell(
			cell,
			|| {
				ffi::glowcap_host_turn_spawn(
					turn,
					trampoline,
					cell as *mut core::ffi::c_void,
					ctx_free,
					&mut reference,
				)
			},
			|code| code == sys::OK,
		)?;
	}
	Ok(reference.id)
}
