//! Host action park + execute: run `glowcap_host_pump_drain` with sync
//! park-only hooks, then honor each parked arm (dial / flush / close /
//! gift-id / settle / fail). Decode/types and the exhaustive dispatch come
//! from the generated [`host_action_gen`](crate::host_action_gen) module
//! (`zig build gen-binding-host-action`). The CapTP [`Host`](crate::Host) facade
//! and its vow table live in `host/public.rs` and `host/vows.rs`. This module is
//! the drain's park+execute half
//! that [`HostShared::drain`](crate::host::HostShared::drain)
//! drives. Async I/O never runs inside the C callback.

use std::rc::{Rc, Weak};

use crate::dial::run_dial_ticket;
use crate::host::{HostShared, check_host};
use crate::host_action_gen::{self, HostAction, HostActionHandlers};
use crate::session_shared::SessionShared;
use crate::sys::host as ffi;
use crate::{Error, Result, sys};

/// An action this binding could not read.
struct Undecoded {
	/// The vow the action settles, when it settles one.
	vow: Option<u64>,
	error: Error,
}

/// One action a drain handed out.
pub(crate) struct Parked {
	action: core::result::Result<HostAction, Undecoded>,
	// A drain can await an earlier effect while this session is released and
	// its FFI address reused. The action keeps its identity, not its lifetime.
	session: Option<Weak<SessionShared>>,
}

impl Parked {
	#[cfg(test)]
	pub(crate) fn planted(action: HostAction) -> Self {
		Self {
			action: Ok(action),
			session: None,
		}
	}
}

fn bind_sessions(host: &HostShared, actions: &mut [Parked]) {
	for parked in actions {
		if let Ok(HostAction::Flush { session } | HostAction::Close { session, .. }) = &parked.action {
			parked.session = host.sessions.borrow().get(session).map(Rc::downgrade);
		}
	}
}

/// Sync park arm for every `GlowcapHostPumpHooks` slot: decode+append, set
/// progress, return. Views are copied inside [`host_action_gen::decode`]
/// before the next pop frees them. An action that cannot be read is parked as
/// its own failure, because the Host offers a refused action again on every
/// drain, ahead of all the others.
unsafe extern "C" fn park_arm(
	ctx: *mut core::ffi::c_void,
	_host: *mut ffi::GlowcapHost,
	action: *const ffi::GlowcapHostAction,
	out_progressed: *mut u32,
) -> i32 {
	if ctx.is_null() || action.is_null() {
		return sys::ERR_NULL_POINTER;
	}
	// SAFETY: `action` is non-null (checked above) and points to the `GlowcapHostAction` the C side passed to this arm,
	// whose views stay host-owned until the next pop, after this callback has returned.
	let action = unsafe { &*action };
	let action = host_action_gen::decode(action).map_err(|error| Undecoded {
		vow: matches!(
			action.kind,
			host_action_gen::HOST_ACTION_SETTLE | host_action_gen::HOST_ACTION_FAIL
		)
		.then_some(action.ticket),
		error,
	});
	// SAFETY: `ctx` is non-null (checked above) and is the `&mut Vec<Parked>` that `park` put in the hooks struct,
	// live for the whole `glowcap_host_pump_drain` call; the pump invokes the arms one at a time, so this is the only
	// reference to it.
	let parked = unsafe { &mut *ctx.cast::<Vec<Parked>>() };
	parked.push(Parked { action, session: None });
	if !out_progressed.is_null() {
		// SAFETY: `out_progressed` is non-null (checked just above) and points to a `u32` the C side gave this callback
		// for the arm to write.
		unsafe { *out_progressed = 1 };
	}
	sys::OK
}

/// Run `glowcap_host_pump_drain` with park-only arms. Return decoded actions
/// in queue order, and whether the Host yielded with work left. A drain that
/// fails has already handed out the actions it returns, and the Host keeps
/// only the rest for the next drain. The hooks struct and the parked vec stay
/// alive for the duration of the C call.
pub(crate) fn park(host: &HostShared) -> (Vec<Parked>, Result<bool>) {
	#[cfg(test)]
	if host.kicks.starved.get() {
		let refused = Error::with_detail(sys::ERR_INTERNAL, "host: OutOfMemory".to_string());
		return (Vec::new(), Err(refused));
	}
	let mut parked: Vec<Parked> = Vec::new();
	#[cfg(test)]
	{
		parked.append(&mut host.kicks.planted.borrow_mut());
		// Like the C drain, hand RESUME back as a yield after the batch.
		if matches!(parked.last().map(|parked| &parked.action), Some(Ok(HostAction::Resume))) {
			parked.pop();
			return (parked, Ok(true));
		}
	}
	let first_new = parked.len();
	let hooks = ffi::GlowcapHostPumpHooks {
		ctx: (&raw mut parked).cast(),
		flush: Some(park_arm),
		close: Some(park_arm),
		need_gift_id: Some(park_arm),
		complete: Some(park_arm),
		dial: Some(park_arm),
	};
	let mut acted: u32 = 0;
	let mut yielded: u32 = 0;
	// SAFETY: `host.raw()` is the `GlowcapHost` handle `HostShared` owns from `glowcap_host_new_in`, released only by
	// its teardown, and the `&HostShared` borrow keeps it for the call; `hooks` is a local `GlowcapHostPumpHooks` whose
	// `ctx` is `parked`, and `acted` and `yielded` are local out-parameters the callee writes, all live for the call.
	let drained = check_host(unsafe { ffi::glowcap_host_pump_drain(host.raw(), &hooks, &mut acted, &mut yielded) });
	// Callbacks defer session release. Bind these actions before the drain
	// applies deferred releases or awaits an action from this batch.
	bind_sessions(host, &mut parked[first_new..]);
	(parked, drained.map(|()| yielded != 0))
}

/// Per-arm I/O for the generated [`host_action_gen::dispatch`] inventory.
struct Handlers<'a> {
	host: &'a Rc<HostShared>,
	session: Option<Weak<SessionShared>>,
}

impl Handlers<'_> {
	fn session(&self, raw: *mut ffi::GlowcapHostSession) -> Option<Rc<SessionShared>> {
		self.session
			.as_ref()?
			.upgrade()
			.filter(|session| session.raw_session() == raw)
	}
}

/// Answer one gift ticket, once. The Host settles the ticket whatever it
/// returns, except when it finds the answer malformed. That ticket is failed
/// here, so its waiter settles too. A failed draw is recorded here, because the
/// Host is told only that the gift failed.
fn answer_gift_id<E: core::fmt::Display>(
	draw: impl FnOnce() -> core::result::Result<[u8; 32], E>,
	record: impl FnOnce(&Error),
	provide: impl FnOnce(&[u8; 32]) -> Result<()>,
	failed: impl FnOnce() -> Result<()>,
) -> Result<()> {
	let gift_id = match draw() {
		Ok(gift_id) => gift_id,
		Err(error) => {
			let detail = format!("no entropy for a gift id: {error}");
			record(&Error::with_detail(sys::ERR_INTERNAL, detail));
			return failed();
		}
	};
	provide(&gift_id).map_err(|refused| match refused.code() {
		sys::ERR_INVALID_ARGUMENT | sys::ERR_NULL_POINTER => crate::retain_cleanup_failure(refused, failed()),
		_ => refused,
	})
}

impl HostActionHandlers for Handlers<'_> {
	async fn dial(&self, ticket: u64, route_index: usize) -> Result<()> {
		let spawned = self.host.spawn_dial_task(ticket, route_index, move |host| async move {
			if let Err(error) = run_dial_ticket(&host, ticket, route_index).await {
				host.report_host_failure("host.action", &error);
				return;
			}
			// A reported dial outcome can advance close-relevant state even
			// when the drain below finds nothing queued, so the detached task
			// wakes the parked close drivers itself.
			host.note_close_activity();
			host.drive().await;
		});
		let (reason, refused) = match spawned {
			Ok(true) => return Ok(()),
			Ok(false) => ("dial executor unavailable".to_string(), None),
			Err(error) => (error.to_string(), Some(error)),
		};
		let unreachable = crate::RouteFailure::PeerUnreachable;
		let report = crate::dial::report_dial_failure(self.host, ticket, route_index, unreachable, &reason).await;
		report.map_err(|unreported| match refused {
			Some(primary) => primary.with_secondary(unreported),
			None => unreported,
		})
	}

	async fn flush(&self, session: *mut ffi::GlowcapHostSession) -> Result<()> {
		let target = self.session(session);
		match target {
			Some(session) => {
				// The session's writer task owns the write, so this drain, and the
				// serve loop running it, keeps reading while the partner is slow to.
				if let Err(error) = crate::pump::writer::request_flush(&session) {
					session.fail_write(error);
				}
				// The serve result and pending vows carry this session-scoped
				// failure. It is handled here so an unrelated Host drain does not
				// report the same transport loss a second time.
				Ok(())
			}
			None => Ok(()),
		}
	}

	async fn close(&self, session: *mut ffi::GlowcapHostSession, result: i32) -> Result<()> {
		let target = self.session(session);
		if let Some(session) = target {
			session.record_close_result(result);
			if let Err(error) = crate::pump::writer::close_after_flush(&session) {
				session.fail_write(error);
			}
		}
		Ok(())
	}

	async fn need_gift_id(&self, ticket: u64) -> Result<()> {
		answer_gift_id(
			|| {
				let mut gift_id = [0u8; 32];
				getrandom::fill(&mut gift_id).map(|()| gift_id)
			},
			|error| self.host.report_host_failure("host.action", error),
			|gift_id| {
				// SAFETY: `self.host.raw()` is the `GlowcapHost` handle `HostShared` owns from `glowcap_host_new_in`,
				// released only by its teardown, and the `&Rc<HostShared>` borrow keeps it for the call; `gift_id` is
				// the `[u8; 32]` borrowed by the closure, whose pointer and length stay live for the call.
				check_host(unsafe {
					ffi::glowcap_host_provide_gift_id(self.host.raw(), ticket, gift_id.as_ptr(), gift_id.len())
				})
			},
			// SAFETY: `self.host.raw()` is the `GlowcapHost` handle `HostShared` owns from `glowcap_host_new_in`,
			// released only by its teardown, and the `&Rc<HostShared>` borrow keeps it for the call; `ticket` is a
			// plain integer argument.
			|| check_host(unsafe { ffi::glowcap_host_gift_id_failed(self.host.raw(), ticket) }),
		)
	}

	async fn settle(&self, ticket: u64, value: crate::Argument) -> Result<()> {
		self.host.settle_vow(ticket, Ok(value));
		Ok(())
	}

	async fn fail(
		&self,
		ticket: u64,
		result: i32,
		cause: crate::sys::GlowcapBreakCause,
		message: String,
	) -> Result<()> {
		self.host
			.settle_vow(ticket, Err(Error::with_detail(result, message).with_raw_cause(cause)));
		Ok(())
	}

	async fn resume(&self) -> Result<()> {
		Ok(())
	}

	async fn cancel_dial(&self, ticket: u64, route_index: usize) -> Result<()> {
		// A connector pumps Host actions during its own handshake. Give the
		// cancellation to a sibling task so even that drain can retire it.
		let host = Rc::clone(self.host);
		let registration = host.start_owned_task()?;
		if crate::host::try_spawn_local(async move {
			let _registration = registration;
			if let Err(error) = host.cancel_dial_task(ticket, route_index).await {
				host.report_host_failure("host.action", &error);
			}
			host.kick_committed();
		}) {
			return Ok(());
		}
		self.host.cancel_dial_task(ticket, route_index).await
	}
}

/// The executor is dumb: every decision was already made in the
/// core. Each arm is pure I/O or marshalling. The kind inventory lives in
/// generated [`host_action_gen::dispatch`]: a new kind fails compile. An action
/// that could not be read breaks the vow it would have settled, and its failure
/// is returned like any other action's.
pub(crate) async fn run(host: &Rc<HostShared>, action: Parked) -> Result<()> {
	let Parked { action, session } = action;
	match action {
		Ok(action) => host_action_gen::dispatch(action, &Handlers { host, session }).await,
		Err(Undecoded { vow, error }) => {
			if let Some(vow) = vow {
				host.settle_vow(vow, Err(error.clone()));
			}
			Err(error)
		}
	}
}

#[cfg(test)]
mod tests {
	use super::*;

	/// Answer a ticket whose id the Host refuses with `code`, and return the
	/// error beside how often the ticket was failed.
	fn refuse_gift_id(code: i32) -> (Error, u32) {
		let mut failed = 0;
		let refused = answer_gift_id(
			|| Ok::<_, &str>([0u8; 32]),
			|error| panic!("a drawn id recorded {error}"),
			|_| Err(Error::with_detail(code, "ticket refused".to_string())),
			|| {
				failed += 1;
				Ok(())
			},
		);
		(refused.expect_err("the refusal is reported"), failed)
	}

	/// The Host leaves a ticket pending only when the answer was malformed, so
	/// that ticket is failed and its waiter settles.
	#[test]
	fn a_malformed_gift_id_answer_settles_its_ticket() {
		for (code, fails) in [
			(sys::ERR_INVALID_ARGUMENT, 1),
			(sys::ERR_NULL_POINTER, 1),
			(sys::ERR_INTERNAL, 0),
		] {
			let (refused, failed) = refuse_gift_id(code);
			assert_eq!((refused.code(), failed), (code, fails));
		}
	}

	/// The Host learns only that the gift failed, so the reason a draw failed is
	/// on the failure list once by the time the ticket is failed.
	#[test]
	fn a_failed_draw_is_recorded_before_its_ticket_fails() {
		let host = crate::Host::new_host();
		let mut listed = Vec::new();
		answer_gift_id(
			|| Err::<[u8; 32], _>("source unavailable"),
			|error| host.shared().report_host_failure("host.action", error),
			|_| panic!("entropy failure reached provide"),
			|| {
				listed = host.take_failures()?;
				Ok(())
			},
		)
		.expect("the ticket is failed");
		let [failure] = &listed[..] else { panic!("{listed:?}") };
		assert_eq!(failure.operation, "host.action");
		assert!(
			failure
				.primary_message
				.contains("no entropy for a gift id: source unavailable")
		);
		assert!(host.take_failures().unwrap().is_empty());
	}

	/// A dial report refused for want of memory is made again at each tick of the
	/// Host's one clock, which is already running here, until the Host takes it.
	#[tokio::test(start_paused = true)]
	async fn a_dial_report_without_memory_is_made_again() {
		let reports = async {
			let host = crate::Host::new_host().shared();
			let interval = std::time::Duration::from_millis(sys::HOST_MEMORY_RETRY_MS as u64);
			let started = tokio::time::Instant::now();
			host.start_tick();
			tokio::time::sleep(interval / 2).await;
			let report = || {
				let mut tries = 0;
				crate::dial::submit_dial_report(&host, move || {
					tries += 1;
					Ok(if tries < 4 { sys::ERR_INTERNAL } else { sys::OK })
				})
			};
			let (first, second) = tokio::join!(report(), report());
			assert!(first.unwrap() && second.unwrap());
			assert_eq!(started.elapsed(), interval * 3);
		};
		tokio::task::LocalSet::new().run_until(reports).await;
	}

	#[tokio::test]
	async fn a_released_host_refuses_a_gift_id() {
		let host = crate::Host::new_host();
		tokio::task::LocalSet::new()
			.run_until(host.close(crate::PendingWork::Cancel))
			.await
			.unwrap();
		let shared = host.shared();
		let refusal = run(&shared, Parked::planted(HostAction::NeedGiftId { ticket: 1 }))
			.await
			.expect_err("a released Host must refuse a gift id");
		assert_eq!(refusal.code(), sys::ERR_NULL_POINTER);
		assert!(host.take_failures().unwrap().is_empty());
	}

	/// Offer `action` to the arm as the Host's drain does.
	fn offer(action: &ffi::GlowcapHostAction, parked: &mut Vec<Parked>) -> i32 {
		// SAFETY: `ctx` points to the caller's live vec, `action` is a live borrow, and the null host and null
		// `out_progressed` are the shapes the arm ignores or checks for.
		unsafe {
			park_arm(
				core::ptr::from_mut(parked).cast(),
				core::ptr::null_mut(),
				action,
				core::ptr::null_mut(),
			)
		}
	}

	#[tokio::test]
	async fn parked_session_actions_do_not_follow_a_reused_address() {
		tokio::task::LocalSet::new()
			.run_until(async {
				let host = crate::Host::new_host();
				let shared = host.shared();
				let locator = crate::Locator::bare(crate::abi_constants::TRANSPORT_TCP, "127.0.0.1:1");
				let locator = crate::uri::OwnedLocator::new(&locator).unwrap();
				let view = locator.borrow_view().unwrap();
				let mut raw = core::ptr::null_mut();
				// SAFETY: This Host is live, `locator` owns the view through the call, and `raw` is a local output.
				check_host(unsafe { ffi::glowcap_host_session_open_dialed_locator(shared.raw(), view, &mut raw) })
					.unwrap();
				let wrap_session = || {
					let (stream, _) = tokio::io::duplex(64);
					SessionShared::new_channel(raw, Rc::clone(&shared), crate::Channel::stream(stream))
				};
				let original = wrap_session();
				let (mut parked, drained) = park(&shared);
				drained.unwrap();
				assert!(
					parked
						.iter()
						.any(|entry| matches!(entry.action, Ok(HostAction::Flush { .. })))
				);
				let mut close = Vec::new();
				// SAFETY: This C record contains integers, pointers and nested C records that accept all-zero bytes.
				let mut action = unsafe { core::mem::zeroed::<ffi::GlowcapHostAction>() };
				action.session = raw;
				action.kind = host_action_gen::HOST_ACTION_CLOSE;
				action.result = sys::ERR_TIMEOUT;
				assert_eq!(offer(&action, &mut close), sys::OK);
				bind_sessions(&shared, &mut close);
				parked.extend(close);
				assert_eq!(Rc::strong_count(&original), 2, "parking kept the session alive");

				tokio::task::yield_now().await;
				// Reuse the address at the registry boundary. The Host keeps its
				// actual handle alive until the test releases the replacement.
				original.commit_ffi_release();
				let replacement = wrap_session();
				for stale in parked.drain(..) {
					run(&shared, stale).await.unwrap();
				}
				let stale = (
					original.close_result.get(),
					replacement.close_result.get(),
					Rc::strong_count(&replacement),
				);
				assert_eq!(offer(&action, &mut parked), sys::OK);
				bind_sessions(&shared, &mut parked);
				run(&shared, parked.pop().unwrap()).await.unwrap();
				let fresh = replacement.close_result.get();
				shared.release_ffi_session(raw);
				replacement.commit_ffi_release();
				assert_eq!(stale, (None, None, 2));
				assert_eq!(fresh, Some(sys::ERR_TIMEOUT));
				host.close(crate::PendingWork::Cancel).await.unwrap();
			})
			.await;
	}

	/// An action the binding cannot read is accepted, so the Host never offers
	/// it again. It is recorded once and its vow breaks. The actions behind it
	/// run in the same drain.
	#[tokio::test(start_paused = true)]
	async fn an_unreadable_action_fails_alone() {
		let failing = async {
			let host = crate::Host::new_host();
			let shared = host.shared();
			shared.vow_minted(7, None);
			shared.vow_minted(8, None);
			// SAFETY: `GlowcapHostAction` is a plain C struct of integers, null pointers, and nested plain C structs;
			// all-zero is a valid value, and each action below sets the fields it exercises before the arm reads them.
			let blank = || unsafe { core::mem::zeroed::<ffi::GlowcapHostAction>() };
			let mut unknown_kind = blank();
			unknown_kind.kind = u32::MAX;
			unknown_kind.ticket = 8;
			let mut unknown_value = blank();
			unknown_value.kind = host_action_gen::HOST_ACTION_SETTLE;
			unknown_value.ticket = 7;
			unknown_value.value.kind = u32::MAX;
			let mut readable = blank();
			readable.kind = host_action_gen::HOST_ACTION_FAIL;
			readable.ticket = 8;
			readable.result = sys::ERR_BROKEN;
			let mut parked = Vec::new();
			for action in [&unknown_kind, &unknown_value, &readable] {
				assert_eq!(offer(action, &mut parked), sys::OK);
			}
			shared.kicks.planted.borrow_mut().extend(parked);
			assert!(shared.drain().await.unwrap(), "the drain did not finish");
			let broken = shared.observe_vow(7).await.unwrap_err();
			assert!(broken.to_string().contains("unknown argument kind"), "{broken}");
			assert_eq!(shared.observe_vow(8).await.unwrap_err().code(), sys::ERR_BROKEN);
			let failures = host.take_failures().unwrap();
			let messages: Vec<_> = failures
				.iter()
				.map(|failure| (failure.operation.as_str(), failure.primary_message.as_str()))
				.collect();
			assert!(
				matches!(messages[..], [("host.action", kind), ("host.action", value)]
					if kind.contains("unknown host action kind") && value.contains("unknown argument kind")),
				"{messages:?}"
			);
			host.close(crate::PendingWork::Cancel).await.unwrap();
		};
		tokio::task::LocalSet::new().run_until(failing).await;
	}
}
