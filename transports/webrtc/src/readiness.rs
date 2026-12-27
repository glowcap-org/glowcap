//! The endpoint's readiness subscriptions and the C calls that borrow and
//! drain them.

use std::os::fd::AsRawFd;
use std::sync::OnceLock;

use super::*;

/// One consumer's readiness channel, opened when that consumer first asks for
/// its descriptor or drains it. Records are queued until their consumer drains
/// them, so a channel nobody reads would grow by one record for every peer the
/// endpoint ever created. An endpoint therefore keeps a channel only for a
/// consumer that asked, and events published before that are not replayed.
#[derive(Default)]
pub(crate) struct Subscription(OnceLock<Arc<Readiness>>);

impl Subscription {
	/// `None` only when the self-pipe could not be created. A later call tries
	/// again.
	pub(crate) fn open(&self) -> Option<&Arc<Readiness>> {
		if self.0.get().is_none()
			&& let Some(readiness) = Readiness::new()
		{
			// tolerant: a concurrent opener won, and its channel is the one returned below.
			let _ = self.0.set(readiness);
		}
		self.0.get()
	}

	/// The channel, when a consumer has opened it.
	pub(crate) fn get(&self) -> Option<Arc<Readiness>> {
		self.0.get().cloned()
	}

	pub(crate) fn signal(&self, subject: usize, events: u32) {
		if let Some(readiness) = self.0.get() {
			readiness.signal(subject, events);
		}
	}

	fn fd(&self) -> i32 {
		self.open().map_or(-1, |readiness| readiness.reader.as_raw_fd())
	}

	/// Drain into the caller's records. A null `out` or zero capacity drains
	/// nothing and answers 0, and an unrepresentable capacity answers `ERR`.
	///
	/// # Safety
	/// When `out_cap` is nonzero, `out` addresses that many aligned, writable
	/// records that nothing else accesses during the call.
	unsafe fn drain_into(&self, out: *mut GlowcapWebrtcReadyEvent, out_cap: usize) -> isize {
		if out.is_null() || out_cap == 0 {
			return 0;
		}
		// SAFETY: this function's `# Safety` contract. The slots are the only reference to the records and are dropped
		// when this call returns.
		let Some(dest) = (unsafe { caller_out(out, out_cap) }) else {
			return ERR as isize;
		};
		match self.open() {
			Some(readiness) => readiness.drain(dest) as isize,
			None => ERR as isize,
		}
	}
}

/// Borrow the endpoint's readiness fd. It remains valid until endpoint free.
/// The first call or the first drain opens the subscription, so borrow the fd
/// before creating peers: an event published earlier is not recorded. Returns
/// -1 if the channel could not be created.
///
/// # Safety
/// `endpoint` must be a live endpoint handle.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn glowcap_webrtc_sidecar_endpoint_readiness_fd(endpoint: *const GlowcapWebrtcEndpoint) -> i32 {
	// SAFETY: the handle contract `borrowed` states.
	unsafe { borrowed(endpoint, -1, |endpoint| endpoint.inner.readiness.fd()) }
}

/// Drain up to `out_cap` endpoint readiness records without allocation.
///
/// # Safety
/// `endpoint` must be live. When `out_cap` is nonzero, `out` must address that
/// many aligned, writable records that nothing else accesses during the call.
/// A null `out` or zero capacity drains nothing and answers 0. A non-null
/// `out` with an unrepresentable capacity is refused with `ERR`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn glowcap_webrtc_sidecar_endpoint_drain_ready(
	endpoint: *const GlowcapWebrtcEndpoint,
	out: *mut GlowcapWebrtcReadyEvent,
	out_cap: usize,
) -> isize {
	// SAFETY: the handle contract `borrowed` states, and the caller's records as this function's contract states.
	unsafe {
		borrowed(endpoint, ERR as isize, |endpoint| {
			endpoint.inner.readiness.drain_into(out, out_cap)
		})
	}
}

/// Borrow an independent readiness descriptor for a generic driver provider.
/// It opens the same way as `glowcap_webrtc_sidecar_endpoint_readiness_fd`, so
/// an endpoint pays only for the consumers it has.
///
/// # Safety
/// `endpoint` must be a live endpoint handle.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn glowcap_webrtc_sidecar_endpoint_driver_readiness_fd(
	endpoint: *const GlowcapWebrtcEndpoint,
) -> i32 {
	// SAFETY: the handle contract `borrowed` states.
	unsafe { borrowed(endpoint, -1, |endpoint| endpoint.inner.driver_readiness.fd()) }
}

/// Drain the generic driver's independent readiness subscription.
///
/// # Safety
/// `endpoint` must be live. When `out_cap` is nonzero, `out` must address that
/// many aligned, writable records that nothing else accesses during the call.
/// A null `out` or zero capacity drains nothing and answers 0. A non-null
/// `out` with an unrepresentable capacity is refused with `ERR`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn glowcap_webrtc_sidecar_endpoint_drain_driver_ready(
	endpoint: *const GlowcapWebrtcEndpoint,
	out: *mut GlowcapWebrtcReadyEvent,
	out_cap: usize,
) -> isize {
	// SAFETY: the handle contract `borrowed` states, and the caller's records as this function's contract states.
	unsafe {
		borrowed(endpoint, ERR as isize, |endpoint| {
			endpoint.inner.driver_readiness.drain_into(out, out_cap)
		})
	}
}
