//! Peer admission and the signaling exchange: peer creation, offer and
//! answer minting, remote descriptions, and ICE candidates in both
//! directions.

use super::*;

pub(crate) fn mint_peer_id(endpoint: &EndpointInner) -> Option<usize> {
	endpoint
		.next_peer_id
		.try_update(Ordering::Relaxed, Ordering::Relaxed, |id| id.checked_add(1))
		.ok()
		.filter(|id| *id != 0)
}

/// Create a peer. `is_offerer` chooses the role: an offerer creates the `ocapn`
/// data channel now. An answerer installs it when `on_data_channel` fires.
/// Returns a heap `GlowcapWebrtcPeer` the caller frees with `peer_free`, or null
/// on failure.
///
/// # Safety
/// `endpoint` is null or stays live for the call. The caller owns a non-null
/// result and must free it exactly once
/// with `glowcap_webrtc_sidecar_peer_free`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn glowcap_webrtc_sidecar_peer_new(
	endpoint: *mut GlowcapWebrtcEndpoint,
	is_offerer: i32,
) -> *mut GlowcapWebrtcPeer {
	catch_unwind(AssertUnwindSafe(|| {
		// SAFETY: `endpoint` is a live handle from `endpoint_new`.
		let endpoint = match unsafe { endpoint.as_ref() } {
			Some(endpoint) => &endpoint.inner,
			None => return std::ptr::null_mut(),
		};
		let id = match mint_peer_id(endpoint) {
			Some(id) => id,
			None => return std::ptr::null_mut(),
		};
		let shared = Arc::new(PeerShared::new(Arc::clone(endpoint), id));
		let handler = Arc::new(PeerEvents {
			shared: Arc::downgrade(&shared),
		});
		let pc = match peer_connection::build(
			endpoint.runtime(),
			handler,
			&endpoint.ice_servers,
			endpoint.include_loopback,
			SCTP_RECEIVE_BUFFER_BOUND,
			OUTBOUND_BUFFER_BOUND,
		) {
			Some(pc) => pc,
			None => return std::ptr::null_mut(),
		};
		*shared.pc.lock().unwrap() = Some(Arc::downgrade(&pc));
		if shared.open.lock().unwrap().closed {
			close_shared_async(&shared);
			return std::ptr::null_mut();
		}

		if is_offerer != 0 {
			let init = RTCDataChannelInit {
				ordered: true,
				..Default::default()
			};
			let created = pc.create_data_channel(CHANNEL_LABEL, Some(init));
			let Some(Ok(dc)) = peer_connection::step(endpoint.runtime(), created) else {
				// No peer handle will reach the caller to initiate shutdown.
				close_shared_async(&shared);
				return std::ptr::null_mut();
			};
			*shared.dc.lock().unwrap() = Some(dc.clone());
			wire_channel(dc, &shared);
		}

		let peer = Box::new(GlowcapWebrtcPeer { shared, pc });
		Box::into_raw(peer)
	}))
	.unwrap_or(std::ptr::null_mut())
}

/// A caller's string out-parameter: `cap` bytes at `out`, plus the optional
/// `out_len` word that always receives the length the text needs, so a refused
/// write tells the caller what buffer to come back with.
///
/// Building one is the unsafe act, and it happens once per entry point. After
/// that the buffer's bounds are this value's own, so writing through it is
/// ordinary safe code, which is the difference between stating the caller's
/// contract once and restating it at every write.
pub(crate) struct OutText {
	out: *mut u8,
	cap: usize,
	out_len: *mut usize,
}

impl OutText {
	/// # Safety
	/// `out` is null or points to `cap` writable bytes, and `out_len` is null or
	/// points to one writable `usize`. Both stay valid while this value lives.
	pub(crate) unsafe fn new(out: *mut u8, cap: usize, out_len: *mut usize) -> Self {
		Self { out, cap, out_len }
	}

	fn report_len(&self, len: usize) {
		// SAFETY: `new`'s contract makes `out_len` null or one writable word, and `as_mut` maps null to `None`.
		if let Some(slot) = unsafe { self.out_len.as_mut() } {
			*slot = len;
		}
	}

	/// Copy `text` in. `OK` when it fit, `BUFFER_TOO_SMALL` when the caller must
	/// retry with the length now reported.
	pub(crate) fn write(&self, text: &str) -> i32 {
		let bytes = text.as_bytes();
		let slots = if self.too_small(text) {
			None
		} else {
			// SAFETY: `new`'s contract gives `cap` writable bytes at `out`, and this arm holds the text to that.
			unsafe { caller_out(self.out, bytes.len()) }
		};
		let Some(slots) = slots else {
			return BUFFER_TOO_SMALL;
		};
		slots.write_copy_of_slice(bytes);
		OK
	}

	/// True when the caller's buffer cannot hold `text`. Reports the length
	/// either way. A call asks this before a step it cannot repeat, so the
	/// retry it invites can still succeed.
	pub(crate) fn too_small(&self, text: &str) -> bool {
		self.report_len(text.len());
		text.len() > self.cap || self.out.is_null()
	}

	/// True when `text` is past the hard signaling cap, so no caller buffer can
	/// make the call succeed. Reports the length anyway, for the diagnostic.
	pub(crate) fn too_large_to_signal(&self, text: &str) -> bool {
		if signal_output_fits(text) {
			return false;
		}
		self.report_len(text.len());
		true
	}
}

pub(crate) fn signal_output_fits(text: &str) -> bool {
	text.len() <= MAX_SIGNAL_BYTES
}

/// Borrow a caller's SDP text, refusing null, an oversized length, and invalid UTF-8.
///
/// # Safety
/// `ptr` points to `len` readable bytes that nothing modifies for `'a`.
pub(crate) unsafe fn signal_text<'a>(ptr: *const u8, len: usize) -> Option<&'a str> {
	if ptr.is_null() || len > MAX_SIGNAL_BYTES {
		return None;
	}
	// SAFETY: the `# Safety` contract has `ptr` address `len` readable bytes that nothing modifies for `'a`.
	std::str::from_utf8(unsafe { caller_slice(ptr, len) }?).ok()
}

/// Borrow a caller's ICE candidate JSON, refusing null, an oversized length, and
/// invalid UTF-8.
///
/// # Safety
/// `ptr` points to `len` readable bytes that nothing modifies for `'a`.
pub(crate) unsafe fn candidate_text<'a>(ptr: *const u8, len: usize) -> Option<&'a str> {
	if ptr.is_null() || len > MAX_ICE_CANDIDATE_BYTES {
		return None;
	}
	// SAFETY: as `signal_text`, under the candidate bound.
	std::str::from_utf8(unsafe { caller_slice(ptr, len) }?).ok()
}

pub(crate) fn write_local_candidate(queue: &mut CandidateQueue, out: &OutText) -> i32 {
	let text = match queue.items.front() {
		Some(text) => text.as_str(),
		None => return WOULD_BLOCK,
	};
	let rc = out.write(text);
	if rc == OK {
		queue.release_front();
	}
	rc
}

/// Admit mutation only while the handle still represents a live channel.
/// A timed-out operation can leave a partially updated description behind.
///
/// # Safety
/// The handle must satisfy the same contract as borrowed.
unsafe fn with_live_peer(peer: *const GlowcapWebrtcPeer, body: impl FnOnce(&GlowcapWebrtcPeer) -> i32) -> i32 {
	// SAFETY: the caller guarantees the handle remains valid for this borrow.
	unsafe {
		borrowed(peer, ERR, |peer| {
			if peer.shared.open.lock().unwrap().closed {
				return CLOSED;
			}
			body(peer)
		})
	}
}

fn signal_step<T: Send, E: Send>(
	peer: &GlowcapWebrtcPeer,
	future: impl Future<Output = Result<T, E>> + Send,
) -> Result<T, i32> {
	let result = peer_connection::step(peer.shared.endpoint.runtime(), future);
	finish_step(&peer.shared, result)
}

pub(super) fn finish_step<T, E>(shared: &Arc<PeerShared>, result: Option<Result<T, E>>) -> Result<T, i32> {
	match result {
		Some(Ok(value)) => Ok(value),
		Some(Err(_)) => Err(ERR),
		None => {
			// The library may already have changed the peer before suspension.
			publish_peer_failed(shared);
			Err(SIGNAL_TIMEOUT)
		}
	}
}

/// Produce this peer's SDP offer: `create_offer` then `set_local_description`,
/// writing the offer SDP into `(out, cap)`. Offerer only.
///
/// # Safety
/// `peer` per `borrowed`. `out`/`out_len` per `OutText::new`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn glowcap_webrtc_sidecar_peer_create_offer(
	peer: *mut GlowcapWebrtcPeer,
	out: *mut u8,
	cap: usize,
	out_len: *mut usize,
) -> i32 {
	// SAFETY: the out-parameter contract this function's own doc states.
	let out = unsafe { OutText::new(out, cap, out_len) };
	let offer = |peer: &GlowcapWebrtcPeer| {
		let offer = match signal_step(peer, peer.pc.create_offer(None)) {
			Ok(value) => value,
			Err(code) => return code,
		};
		if out.too_large_to_signal(&offer.sdp) {
			return SIGNAL_TOO_LARGE;
		}
		if out.too_small(&offer.sdp) {
			return BUFFER_TOO_SMALL;
		}
		if let Err(code) = signal_step(peer, peer.pc.set_local_description(offer.clone())) {
			return code;
		}
		out.write(&offer.sdp)
	};
	// SAFETY: the handle contract `borrowed` states.
	unsafe { with_live_peer(peer, offer) }
}

/// Produce this peer's SDP answer: `create_answer` then `set_local_description`,
/// writing the answer SDP into `(out, cap)`. Answerer only, after the remote
/// offer is set.
///
/// # Safety
/// `peer` per `borrowed`. `out`/`out_len` per `OutText::new`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn glowcap_webrtc_sidecar_peer_create_answer(
	peer: *mut GlowcapWebrtcPeer,
	out: *mut u8,
	cap: usize,
	out_len: *mut usize,
) -> i32 {
	// SAFETY: the out-parameter contract this function's own doc states.
	let out = unsafe { OutText::new(out, cap, out_len) };
	let answer = |peer: &GlowcapWebrtcPeer| {
		let answer = match signal_step(peer, peer.pc.create_answer(None)) {
			Ok(value) => value,
			Err(code) => return code,
		};
		if out.too_large_to_signal(&answer.sdp) {
			return SIGNAL_TOO_LARGE;
		}
		if out.too_small(&answer.sdp) {
			return BUFFER_TOO_SMALL;
		}
		if let Err(code) = signal_step(peer, peer.pc.set_local_description(answer.clone())) {
			return code;
		}
		out.write(&answer.sdp)
	};
	// SAFETY: the handle contract `borrowed` states.
	unsafe { with_live_peer(peer, answer) }
}

/// Set the remote peer's SDP. `is_offer` picks the description type: nonzero for
/// the offerer's offer (set by the answerer), zero for the answerer's answer
/// (set by the offerer). Far candidates that arrived first are added right
/// after, in arrival order. One the connection refuses is dropped, as it would
/// be on its own call after the description, and the rest are still added. A
/// step that times out or finds the peer closed ends the call with that code.
///
/// # Safety
/// `peer` live. `sdp` points to `sdp_len` readable bytes of UTF-8 that nothing
/// modifies during the call, with `sdp_len <= MAX_SIGNAL_BYTES`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn glowcap_webrtc_sidecar_peer_set_remote(
	peer: *mut GlowcapWebrtcPeer,
	sdp: *const u8,
	sdp_len: usize,
	is_offer: i32,
) -> i32 {
	// SAFETY: the `# Safety` contract above has `sdp` address `sdp_len` readable bytes that nothing modifies during the
	// call, and the text is copied before this function returns.
	let text = match unsafe { signal_text(sdp, sdp_len) } {
		Some(text) => text.to_string(),
		None => return ERR,
	};
	let set_remote = |peer: &GlowcapWebrtcPeer| {
		let desc = if is_offer != 0 {
			RTCSessionDescription::offer(text)
		} else {
			RTCSessionDescription::answer(text)
		};
		let desc = match desc {
			Ok(desc) => desc,
			Err(_) => return ERR,
		};
		if let Err(code) = signal_step(peer, peer.pc.set_remote_description(desc)) {
			return code;
		}
		let early = {
			let mut remote = peer.shared.remote_candidates.lock().unwrap();
			remote.description_set = true;
			remote.early.take_all()
		};
		for text in early {
			// Admission already parsed this text, so it parses here.
			let Ok(init) = serde_json::from_str::<RTCIceCandidateInit>(&text) else {
				continue;
			};
			// tolerant: a refused candidate is one path lost. The description
			// is set, and failing the call here would discard the others.
			let code = add_remote_candidate_now(peer, init);
			if code != OK && code != ERR {
				return code;
			}
		}
		OK
	};
	// SAFETY: the handle contract `borrowed` states.
	unsafe { with_live_peer(peer, set_remote) }
}

fn add_remote_candidate_now(peer: &GlowcapWebrtcPeer, init: RTCIceCandidateInit) -> i32 {
	match signal_step(peer, peer.pc.add_ice_candidate(init)) {
		Ok(()) => OK,
		Err(code) => code,
	}
}

/// Add one remote ICE candidate, as the JSON the far peer's
/// `peer_next_local_candidate` produced. Before `peer_set_remote` the candidate
/// is held, under the pending-candidate bound, and added once the description
/// is set.
///
/// # Safety
/// `peer` live. `cand` points to `cand_len` readable bytes of UTF-8 JSON that
/// nothing modifies during the call, with `cand_len <= MAX_ICE_CANDIDATE_BYTES`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn glowcap_webrtc_sidecar_peer_add_remote_candidate(
	peer: *mut GlowcapWebrtcPeer,
	cand: *const u8,
	cand_len: usize,
) -> i32 {
	// SAFETY: the `# Safety` contract above has `cand` address `cand_len` readable bytes that nothing modifies during
	// the call.
	let text = match unsafe { candidate_text(cand, cand_len) } {
		Some(text) => text,
		None => return ERR,
	};
	let add_candidate = |peer: &GlowcapWebrtcPeer| {
		let init: RTCIceCandidateInit = match serde_json::from_str(text) {
			Ok(init) => init,
			Err(_) => return ERR,
		};
		{
			let mut remote = peer.shared.remote_candidates.lock().unwrap();
			if !remote.description_set {
				return if remote.early.admit(text.to_string()) { OK } else { ERR };
			}
		}
		add_remote_candidate_now(peer, init)
	};
	// SAFETY: the handle contract `borrowed` states.
	unsafe { with_live_peer(peer, add_candidate) }
}

/// Drain the next locally gathered ICE candidate into `(out, cap)` as JSON.
/// Returns `OK` with one candidate, `WOULD_BLOCK` when none is pending, or
/// `BUFFER_TOO_SMALL` (the candidate stays queued for the retry).
///
/// # Safety
/// `peer` per `borrowed`. `out`/`out_len` per `OutText::new`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn glowcap_webrtc_sidecar_peer_next_local_candidate(
	peer: *mut GlowcapWebrtcPeer,
	out: *mut u8,
	cap: usize,
	out_len: *mut usize,
) -> i32 {
	// SAFETY: the out-parameter contract this function's own doc states.
	let out = unsafe { OutText::new(out, cap, out_len) };
	let next =
		|peer: &GlowcapWebrtcPeer| write_local_candidate(&mut peer.shared.local_candidates.lock().unwrap(), &out);
	// SAFETY: the handle contract `borrowed` states.
	unsafe { borrowed(peer, ERR, next) }
}
