//! Host reference, vow, and abandoned-reply retirement. Distributed reference
//! GC (ADR-0025) is on by default and set per Host. Vow and deferred-reply
//! cleanup are always active.
//! The Host owns the release queues because a Ref may outlive the
//! session that delivered it.

use std::cell::RefCell;
use std::collections::VecDeque;
use std::rc::{Rc, Weak};

use crate::Argument;
use crate::Ref;
use crate::host::HostShared;
use crate::sys::{self, host as ffi};

/// One public Host vow's release right. The wrapper may die inside a behavior,
/// so Drop only parks the id. The owner-loop drain performs the C call.
pub(crate) struct VowGuard {
	vow: u64,
	host: Weak<HostShared>,
}

impl VowGuard {
	pub(crate) fn new(host: &Rc<HostShared>, vow: u64) -> Self {
		Self {
			vow,
			host: Rc::downgrade(host),
		}
	}
}

impl Drop for VowGuard {
	fn drop(&mut self) {
		if let Some(host) = self.host.upgrade() {
			if host.raw().is_null() {
				return;
			}
			host.vow_gc_pending.borrow_mut().push_back(self.vow);
			host.kick_committed();
		}
	}
}

/// Whether a drop left a release that no drain has made yet.
pub(crate) fn parked(host: &HostShared) -> bool {
	!(host.gc_pending.borrow().is_empty()
		&& host.vow_gc_pending.borrow().is_empty()
		&& host.resolver_abandon_pending.borrow().is_empty())
}

/// Make every parked release, and return whether any left its queue. One the
/// Host refuses holds back no other work. A refusal for want of memory or room
/// clears with time, so that release stays parked for the next drain or the
/// Host's tick, whichever comes first. Any other is for good, so the Host
/// records it and the release is dropped.
///
/// Inside a callback the Host refuses to release a vow, so there every parked
/// release waits for the drain that follows it.
pub(crate) fn release_parked(host: &Rc<HostShared>) -> bool {
	if host.raw().is_null() {
		retire(host);
		return false;
	}
	if crate::trampoline::inside_callback() {
		return false;
	}
	#[cfg(test)]
	if host.kicks.release_starved.get() {
		if parked(host) {
			host.start_tick();
		}
		return false;
	}
	let references = release_each(host, &host.gc_pending, |token| {
		let raw = crate::sys::GlowcapReference { id: token };
		// SAFETY: `host.raw()` is the `GlowcapHost` handle owned by `HostShared`, proven non-null by the `is_null`
		// check above and released only when the Host closes; `raw` is a local `GlowcapReference` borrowed for the call
		// and read only during it. A refusal commits no release, so the token may be tried again.
		unsafe { ffi::glowcap_host_ref_release(host.raw(), &raw, 1) }
	});
	let vows = release_each(host, &host.vow_gc_pending, |vow| {
		host.abandon_vow(vow);
		// SAFETY: as the `glowcap_host_ref_release` call above, for `host.raw()`; the call takes only the integer
		// `vow` by value.
		unsafe { ffi::glowcap_host_vow_release(host.raw(), vow) }
	});
	let resolvers = release_each(host, &host.resolver_abandon_pending, |resolver| {
		let reason = b"deferred reply owner was dropped";
		// SAFETY: as the `glowcap_host_ref_release` call above, for `host.raw()`; `reason` is a local byte-string
		// literal borrowed for the call, and `resolver` is an integer passed by value.
		unsafe { ffi::glowcap_host_resolver_abandon(host.raw(), resolver, reason.as_ptr(), reason.len()) }
	});
	if parked(host) {
		host.start_tick();
	}
	references | vows | resolvers
}

fn release_each(host: &HostShared, parked: &RefCell<VecDeque<u64>>, release: impl Fn(u64) -> i32) -> bool {
	// Try the starting batch once. A callback may park more work during
	// release, so let go of the borrow before crossing the ABI.
	let count = parked.borrow().len();
	let mut released = false;
	for _ in 0..count {
		let Some(id) = parked.borrow_mut().pop_front() else {
			break;
		};
		let rc = release(id);
		if matches!(rc, sys::ERR_INTERNAL | sys::WOULD_BLOCK) {
			// Reuse queue space without copying an error nobody will read.
			parked.borrow_mut().push_back(id);
			continue;
		}
		released = true;
		if let Err(error) = crate::host::check_host(sys::release_result_code(rc)) {
			host.report_host_failure("host.release", &error);
		}
	}
	released
}

/// Drop binding queues after their FFI Host owner has been consumed.
pub(crate) fn retire(host: &HostShared) {
	host.gc_pending.borrow_mut().clear();
	host.vow_gc_pending.borrow_mut().clear();
	host.resolver_abandon_pending.borrow_mut().clear();
}

/// Track an application-owned projection, independent of a Session opt-in.
pub(crate) fn track_owned_argument(host: &Rc<HostShared>, argument: &Argument) {
	visit_references(argument, &mut |reference| reference.track(host));
}

/// Retire manual occurrences discarded before exposure. Existing guarded
/// leaves keep their finalizers; unguarded leaves park one release
/// each, including repeated equal ids. No guard allocation or FFI call.
pub(crate) fn discard_unexposed(host: &Rc<HostShared>, argument: &Argument) {
	if host.raw().is_null() {
		return;
	}
	let mut parked = false;
	visit_references(argument, &mut |reference| {
		if !reference.is_tracked() {
			host.gc_pending.borrow_mut().push_back(reference.id());
			parked = true;
		}
	});
	if parked {
		host.kick_committed();
	}
}

fn visit_references(argument: &Argument, visit: &mut impl FnMut(&Ref)) {
	match argument {
		Argument::Reference(reference) => visit(reference),
		Argument::List(items) | Argument::Set(items) | Argument::Tagged { value: items, .. } => {
			for item in items {
				visit_references(item, visit);
			}
		}
		Argument::Struct(entries) => {
			for (_, value) in entries {
				visit_references(value, visit);
			}
		}
		Argument::Integer(_)
		| Argument::Float(_)
		| Argument::Boolean(_)
		| Argument::Bytes(_)
		| Argument::String(_)
		| Argument::Symbol(_)
		| Argument::Error(_)
		| Argument::Keyword(_)
		| Argument::Void
		| Argument::BigInteger { .. }
		| Argument::Integers(_)
		| Argument::Promise(_) => {}
	}
}

/// The caller still owns a refused release. Only a consumed result spends
/// the occurrence, even when the Host reports a post-commit failure.
pub(crate) fn release_ref(host: &Rc<HostShared>, reference: &Ref) -> crate::Result<()> {
	// A committed release can pump a callback before C returns. No clone
	// may spend this unit again while another retain keeps the id live.
	let raw = reference.begin_release()?;
	// SAFETY: the caller checked the live Host. The reference is a
	// local borrowed for this call and the Host validates its identity.
	let rc = unsafe { ffi::glowcap_host_ref_release(host.raw(), &raw, 1) };
	let result = crate::host::check_host(sys::release_result_code(rc));
	if sys::release_result_consumed(rc) {
		// The final remote retain may have queued a FLUSH on an idle Host.
		host.kick_committed();
	} else {
		reference.restore_refused_release();
	}
	result
}

#[cfg(test)]
mod tests {
	use super::*;

	#[test]
	fn a_release_refused_for_good_is_dropped_and_recorded_once() {
		let owner = crate::Host::new_host();
		let host = owner.shared();
		host.gc_pending.borrow_mut().push_back(u64::MAX);

		assert!(release_parked(&host));
		assert!(!release_parked(&host));
		assert!(!parked(&host));
		let failures = owner.take_failures().unwrap();
		assert_eq!(failures.len(), 1, "{failures:?}");
		assert_eq!(failures[0].operation, "host.release");
	}

	#[test]
	fn a_release_refused_for_now_stays_parked_and_holds_back_no_other() {
		let owner = crate::Host::new_host();
		for code in [sys::ERR_INTERNAL, sys::WOULD_BLOCK] {
			let queue = RefCell::new(VecDeque::from([1, 2, 3]));
			let released = RefCell::new(Vec::new());
			let release = |id| match id {
				2 => code,
				id => {
					released.borrow_mut().push(id);
					sys::OK
				}
			};
			assert!(release_each(&owner.shared(), &queue, release));
			assert_eq!(released.take(), [1, 3]);
			assert_eq!(*queue.borrow(), [2]);
			assert!(!release_each(&owner.shared(), &queue, release), "none left the queue");
		}
		assert!(owner.take_failures().unwrap().is_empty());
	}

	#[test]
	fn a_release_pass_leaves_retries_and_callback_work_in_order() {
		let owner = crate::Host::new_host();
		let queue = RefCell::new(VecDeque::from([1, 2, 3]));
		assert!(release_each(&owner.shared(), &queue, |id| match id {
			1 => sys::ERR_INTERNAL,
			2 => {
				queue.borrow_mut().push_back(4);
				sys::OK
			}
			3 => sys::WOULD_BLOCK,
			_ => panic!("the pass ran a callback's new release"),
		}));
		assert_eq!(*queue.borrow(), [1, 4, 3]);
		assert!(!release_each(&owner.shared(), &queue, |_| sys::WOULD_BLOCK));
		assert_eq!(*queue.borrow(), [1, 4, 3]);
	}

	#[test]
	fn a_release_consumed_with_a_failure_is_recorded_and_never_retried() {
		let owner = crate::Host::new_host();
		for code in [sys::ERR_INTERNAL, sys::WOULD_BLOCK, sys::ERR_SESSION] {
			let queue = RefCell::new(VecDeque::from([1]));
			assert!(release_each(&owner.shared(), &queue, |_| -code));
			assert!(queue.take().is_empty());
			let failures = owner.take_failures().unwrap();
			assert_eq!(failures.len(), 1, "{failures:?}");
			assert_eq!(failures[0].operation, "host.release");
			assert_eq!(failures[0].primary_result, code);
		}
	}

	#[test]
	fn retirement_discards_queues_without_ffi_work() {
		let owner = crate::Host::new_host();
		let host = owner.shared();
		host.gc_pending.borrow_mut().push_back(17);
		host.vow_gc_pending.borrow_mut().push_back(19);
		host.resolver_abandon_pending.borrow_mut().push_back(23);

		retire(&host);

		assert!(host.gc_pending.borrow().is_empty());
		assert!(host.vow_gc_pending.borrow().is_empty());
		assert!(host.resolver_abandon_pending.borrow().is_empty());
	}
}
