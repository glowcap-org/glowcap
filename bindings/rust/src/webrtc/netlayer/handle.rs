//! The C netlayer handle: its construction, its provider package, and the
//! one construction reference it gives the driver or releases itself.

use std::cell::{Cell, RefCell};
use std::collections::HashMap;
use std::ffi::c_void;
use std::rc::Rc;

use super::{
	LibraryVerbs, State, check_webrtc, done_trampoline, record, send_answer_trampoline, send_candidate_trampoline,
	send_offer_trampoline,
};
use crate::Result;
use crate::sys::webrtc as ffi;
use crate::webrtc::{Config, SignalingAuthority};

/// One WebRTC netlayer: the C handle and the signaling state its callbacks
/// read. The driver loop's provider lease keeps the C library calling those
/// callbacks, so the state must outlive the driver that holds the package.
/// The type is private to this module because the borrow checker cannot hold
/// a caller to that: [`provider`](super::provider) and [`listen`](super::listen)
/// are its only constructors, and both hand it to the loop to keep until its
/// driver has been released.
pub(in crate::webrtc) struct Netlayer {
	raw: *mut ffi::GlowcapWebrtcNetlayer,
	state: Rc<State>,
	/// Whether the construction reference is still this handle's to release.
	owns_reference: bool,
}

impl Netlayer {
	/// Create a netlayer that dials and answers through `signaling`.
	pub(in crate::webrtc) fn new(signaling: Rc<dyn SignalingAuthority>, config: &Config) -> Result<Netlayer> {
		crate::require_archive_fingerprint(
			"webrtc",
			// SAFETY: `glowcap_webrtc_archive_fingerprint` takes no arguments and returns a scalar.
			unsafe { ffi::glowcap_webrtc_archive_fingerprint() },
			crate::abi_constants::WEBRTC_ARCHIVE_FINGERPRINT,
		)?;
		let state = Rc::new(State {
			signaling,
			netlayer: Cell::new(core::ptr::null_mut()),
			exchanges: RefCell::new(HashMap::new()),
			verbs: Rc::new(LibraryVerbs),
		});
		// The views borrow `config`, which the callee copies during `netlayer_new`.
		let urls: Vec<Vec<ffi::GlowcapWebrtcStringView>> = config
			.ice_servers
			.iter()
			.map(|server| server.urls.iter().map(|url| view(url)).collect())
			.collect();
		let servers: Vec<ffi::GlowcapWebrtcIceServer> = config
			.ice_servers
			.iter()
			.zip(&urls)
			.map(|(server, urls)| ffi::GlowcapWebrtcIceServer {
				urls: urls.as_ptr(),
				url_count: urls.len(),
				username: view(&server.username),
				credential: view(&server.credential),
			})
			.collect();
		let raw_config = ffi::GlowcapWebrtcConfig {
			ice_servers: if servers.is_empty() {
				core::ptr::null()
			} else {
				servers.as_ptr()
			},
			ice_server_count: servers.len(),
			include_loopback_candidates: u32::from(config.include_loopback_candidates),
			worker_threads: 0,
			signaling: ffi::GlowcapWebrtcSignaling {
				ctx: Rc::as_ptr(&state) as *mut c_void,
				send_offer: Some(send_offer_trampoline),
				send_answer: Some(send_answer_trampoline),
				send_candidate: Some(send_candidate_trampoline),
				done: Some(done_trampoline),
			},
		};
		let mut raw: *mut ffi::GlowcapWebrtcNetlayer = core::ptr::null_mut();
		// SAFETY: `raw_config` is a local `GlowcapWebrtcConfig` whose server and URL views borrow `servers`, `urls`, and
		// `config`, all live for the call, and the callee copies them. `ctx` is the pointer of `state`, which the
		// returned `Netlayer` keeps alive. `raw` is a local out-parameter the callee fills with the new handle.
		check_webrtc(unsafe { ffi::glowcap_webrtc_netlayer_new(&raw_config, &mut raw) })?;
		state.netlayer.set(raw);
		Ok(Netlayer {
			raw,
			state,
			owns_reference: true,
		})
	}

	/// The state the callbacks read, which outlives this handle's place on the
	/// loop: [`super::Server`] hands offers in through it.
	pub(in crate::webrtc) fn state(&self) -> Rc<State> {
		Rc::clone(&self.state)
	}

	/// Return this netlayer's archive-owned provider package.
	pub(in crate::webrtc) fn transport_provider(&self) -> Result<crate::driver_loop::ProviderPackage<'_>> {
		// SAFETY: `GlowcapTransportProvider` is a plain C struct of integers and null pointers, so all-zero is a valid
		// value, and the callee fills it before it is read.
		let mut package: crate::sys::GlowcapTransportProvider = unsafe { core::mem::zeroed() };
		// SAFETY: `self.raw` is the live netlayer handle this `Netlayer` owns. `package` is a local out-parameter the
		// callee fills, and the returned `ProviderPackage` borrows `self` so the handle outlives it.
		check_webrtc(unsafe { ffi::glowcap_webrtc_transport_provider(self.raw, &mut package) })?;
		Ok(crate::driver_loop::ProviderPackage {
			package,
			_owner: core::marker::PhantomData,
		})
	}
}

impl Netlayer {
	/// Give up the construction reference once a driver holds the provider
	/// package. The driver is then the netlayer's last holder, so its close
	/// waits for the peers without blocking and its release does not wait.
	/// The handle stays live for the verbs until that release begins.
	pub(in crate::webrtc) fn lend_to_driver(&mut self) {
		if core::mem::take(&mut self.owns_reference) {
			self.release_reference("webrtc-netlayer-lend-release");
		}
	}

	fn release_reference(&self, operation: &str) {
		// SAFETY: `self.raw` is the handle `glowcap_webrtc_netlayer_new` returned, and `owns_reference` lets this run once.
		if let Err(error) = check_webrtc(crate::sys::release_result_code(unsafe {
			ffi::glowcap_webrtc_netlayer_release(self.raw)
		})) {
			record(operation, error);
		}
	}
}

fn view(text: &str) -> ffi::GlowcapWebrtcStringView {
	ffi::GlowcapWebrtcStringView {
		ptr: text.as_ptr(),
		len: text.len(),
	}
}

/// The driver's release frees the netlayer before it runs the Host's
/// destructors, so the verbs lose the handle for the whole attempt.
impl crate::driver_loop::Lent for Netlayer {
	fn withdraw(&self) {
		self.state.netlayer.set(core::ptr::null_mut());
	}

	fn restore(&self) {
		self.state.netlayer.set(self.raw);
	}
}

impl Drop for Netlayer {
	fn drop(&mut self) {
		// The closed state provides nothing through the handle. A netlayer no
		// driver took still holds the only reference.
		self.state.close();
		if core::mem::take(&mut self.owns_reference) {
			self.release_reference("webrtc-netlayer-drop-release");
		}
	}
}
