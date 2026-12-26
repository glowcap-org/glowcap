//! The Rust WebRTC DataChannel sidecar (ADR-0035).
//!
//! This staticlib wraps WebRTC peers and their reliable, ordered
//! `RTCDataChannel`s behind a narrow C ABI, emitting
//! `libglowcap_webrtc_sidecar.a`. Its only consumer
//! is the Zig sidecar owner, `src/net/transport/webrtc/sidecar.zig`. The crate mirrors the iroh
//! sidecar's shape (ADR-0021), with the differences WebRTC forces:
//!
//! * One endpoint owns the tokio runtime and readiness fd shared by every peer
//!   created from it. Async channel state is reported as endpoint readiness
//!   records carrying stable peer ids. Readiness drains and try-I/O never park
//!   the caller's reactor thread.
//! * A peer has no dialable address, so there is no `connect(addr)`. Instead the
//!   caller drives an out-of-band signaling exchange: the offerer produces an
//!   SDP offer, the answerer an SDP answer, and both trickle ICE candidates.
//!   The caller may carry these strings out of band or through an OCapN signaling
//!   capability. The sidecar only produces and consumes them. It never transports
//!   them. Peer creation and signaling submissions are synchronous control-plane
//!   calls. The readiness path begins once those inputs are submitted.
//! * The `RTCDataChannel` is pollable and exposes send-side backpressure.
//!   C-facing try-writes admit one bounded packet into the sidecar staging
//!   buffer, then an async drain task sends that packet as one DataChannel
//!   message without parking the caller's reactor thread.
//! * One channel, labelled `ocapn`, ordered and reliable, carries one bare
//!   OCapN codec frame per DataChannel message. The offerer creates it. The
//!   answerer receives it through `on_data_channel`.
//! * No panic crosses the FFI boundary: every entry point runs under
//!   `catch_unwind` and maps a panic to the function's error return.
//!
mod channel;
mod close;
mod conn;
mod constants_gen;
mod peer_connection;
mod signaling;

use channel::*;
use close::*;

use std::collections::VecDeque;
use std::os::fd::AsRawFd;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, Weak};

use bytes::BytesMut;
use tokio::sync::{Notify, watch};
use webrtc::data_channel::{DataChannel, DataChannelEvent, RTCDataChannelInit};
use webrtc::peer_connection::{
	PeerConnection, PeerConnectionEventHandler, RTCIceCandidateInit, RTCIceServer, RTCPeerConnectionIceEvent,
	RTCPeerConnectionState, RTCSessionDescription,
};

use glowcap_sidecar_runtime::{RuntimeOwner, TaskBarrier};

#[path = "../../ffi_handles.rs"]
mod ffi_handles;
use ffi_handles::{borrowed, caller_out, caller_slice, reclaimed};

/// The shared readiness channel, drained into this sidecar's own record layout.
type Readiness = glowcap_sidecar_runtime::Readiness<GlowcapWebrtcReadyEvent>;

/// The label of the one data channel a glowcap `webrtc` session runs over. Both
/// peers agree on it out of band. The offerer creates it under this name.
const CHANNEL_LABEL: &str = "ocapn";

/// Worker threads for one endpoint's runtime when the caller names none. Two is
/// enough for the callback and send work of a handful of channels, and it is a
/// per-endpoint cost, so a process holding many endpoints, or one endpoint
/// holding many peers, should say what it wants instead.
const WORKER_THREADS: usize = 2;

// The wire vocabulary shared with the Zig resident, which owns it in
// `src/net/transport/webrtc/sidecar.zig`: the return codes `OK`, `ERR`,
// `WOULD_BLOCK`, `BUFFER_TOO_SMALL`, `SIGNAL_TOO_LARGE`, and `CLOSED`, and the
// readiness bits `EV_*` of one drained record.
// `zig build gen-webrtc-sidecar-constants` writes them into `constants_gen.rs`.
use constants_gen::*;

/// Borrowed UTF-8 text in the sidecar ABI.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct GlowcapWebrtcStringView {
	pub ptr: *const u8,
	pub len: usize,
}

/// One ICE server record. Each endpoint copies these borrowed fields into
/// endpoint-owned WebRTC configuration during construction.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct GlowcapWebrtcIceServer {
	pub urls: *const GlowcapWebrtcStringView,
	pub url_count: usize,
	pub username: GlowcapWebrtcStringView,
	pub credential: GlowcapWebrtcStringView,
}

/// One endpoint's configuration, passed by pointer so a new setting is a field
/// rather than a wider signature every caller has to agree on. What the setting
/// means is documented once, on the C ABI's `GlowcapWebrtcConfig`.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct GlowcapWebrtcEndpointConfig {
	/// Borrowed ICE server records. Null or empty is host candidates only.
	pub ice_servers: *const GlowcapWebrtcIceServer,
	pub ice_server_count: usize,
	/// Nonzero offers loopback ICE candidates, which is what lets two peers in
	/// one process or on one host connect with no STUN.
	pub include_loopback_candidates: u32,
	/// Worker threads for this endpoint's runtime. 0 takes the default.
	pub worker_threads: u32,
}

/// One endpoint readiness record. `subject` is a stable peer id minted by the
/// endpoint and never reused during its lifetime.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct GlowcapWebrtcReadyEvent {
	pub subject: usize,
	pub events: u32,
}

impl From<(usize, u32)> for GlowcapWebrtcReadyEvent {
	fn from((subject, events): (usize, u32)) -> Self {
		GlowcapWebrtcReadyEvent { subject, events }
	}
}

/// Largest DataChannel message glowcap sends or admits. The Zig transport
/// profile publishes the same ceiling so the Host narrows the session frame cap
/// before traffic starts.
const MAX_PACKET_BYTES: usize = constants_gen::TRANSPORT_WEBRTC_MAX_PACKET_BYTES;

/// Largest SDP string accepted through the signaling calls.
const MAX_SIGNAL_BYTES: usize = constants_gen::MAX_SIGNAL_BYTES;
/// Largest ICE-candidate JSON string accepted or retained by the signaling
/// calls. It aliases the signaling cap in Zig, but keeps the retained candidate
/// budget named at the Rust sidecar boundary.
const MAX_ICE_CANDIDATE_BYTES: usize = constants_gen::MAX_ICE_CANDIDATE_BYTES;

/// ICE candidates a peer retains: locally gathered ones waiting for the
/// signaling owner, and far ones that arrived before the remote description.
/// These are control-plane strings, not CapTP bytes, but they are still
/// retained state, and each queue keeps this bound on its own.
const MAX_PENDING_CANDIDATES: usize = constants_gen::MAX_PENDING_ICE_CANDIDATES;
const CANDIDATE_QUEUE_BYTES: usize = constants_gen::PENDING_ICE_CANDIDATE_QUEUE_BYTES;

/// How much unread inbound storage may pile up in the C-facing staging buffer
/// before the sidecar pauses its channel poller. Each packet is charged its
/// bytes plus `INBOUND_PACKET_OVERHEAD`.
const INBOUND_BUFFER_BOUND: usize = constants_gen::DATA_CHANNEL_QUEUE_BYTES;

/// What one staged inbound packet costs beyond its bytes: its queue entry and
/// an allowance for its heap block. The far peer chooses the message size, so
/// without this charge a stream of one-byte messages would hold many times
/// `INBOUND_BUFFER_BOUND` in memory while counting as that many bytes.
const INBOUND_PACKET_OVERHEAD: usize = std::mem::size_of::<BytesMut>() + 32;

/// The SCTP receive window bound passed to `webrtc` 0.20. It is separate from
/// the C-facing staging bound above: the crate may hold bytes it has received
/// but not yet yielded as `DataChannelEvent::OnMessage`.
const SCTP_RECEIVE_BUFFER_BOUND: usize = constants_gen::SCTP_RECEIVE_BUFFER_BYTES;

/// Per-peer outbound byte bound. C-facing try-writes may stage up to this much
/// in the sidecar, and the crate's own send buffer is configured to the same
/// limit so the async drain task is backpressured too.
const OUTBOUND_BUFFER_BOUND: usize = constants_gen::DATA_CHANNEL_QUEUE_BYTES;

/// ICE configuration limits mirrored from the Zig WebRTC resident. They keep
/// the private sidecar FFI boundary bounded when it is called directly.
const MAX_ICE_SERVERS: usize = constants_gen::MAX_ICE_SERVERS;
const MAX_ICE_URLS_PER_SERVER: usize = constants_gen::MAX_ICE_URLS_PER_SERVER;
const MAX_ICE_URL_BYTES: usize = constants_gen::MAX_ICE_URL_BYTES;
const MAX_ICE_CREDENTIAL_BYTES: usize = constants_gen::MAX_ICE_CREDENTIAL_BYTES;

/// Inbound packets staged from polled data-channel messages, drained by
/// C-facing reads. `failed` decides
/// whether an empty terminal read is EOF or `ERR`.
#[derive(Default)]
struct Inbound {
	packets: VecDeque<BytesMut>,
	/// The charge of every staged packet, at most `INBOUND_BUFFER_BOUND`.
	charged_bytes: usize,
	closed: bool,
	failed: bool,
}

impl Inbound {
	/// What a packet of `len` bytes holds against `INBOUND_BUFFER_BOUND`.
	const fn charge(len: usize) -> usize {
		len + INBOUND_PACKET_OVERHEAD
	}

	fn has_room(&self, len: usize) -> bool {
		self.charged_bytes <= INBOUND_BUFFER_BOUND.saturating_sub(Self::charge(len))
	}

	fn push(&mut self, packet: BytesMut) {
		self.charged_bytes += Self::charge(packet.len());
		self.packets.push_back(packet);
	}
}

/// Channel establishment state read by the non-blocking open check. `closed`
/// and `failed` are the peer's single terminal transition and cause.
#[derive(Default)]
struct OpenGate {
	open: bool,
	closed: bool,
	failed: bool,
}

#[derive(Default)]
struct Outbound {
	/// Packets accepted from C try-writers but not yet handed to WebRTC. The C
	/// ABI is synchronous, while `DataChannel::send` still awaits the crate's
	/// async core lock, so this queue is the nonblocking boundary.
	packets: VecDeque<BytesMut>,
	/// Includes bytes being sent by the async drain task, so the bound
	/// covers both queued and in-flight sidecar storage.
	queued_bytes: usize,
	closed: bool,
}

/// A bounded queue of ICE candidates as JSON text, in arrival order.
struct CandidateQueue {
	items: VecDeque<String>,
	queued_bytes: usize,
}

impl CandidateQueue {
	fn new() -> Self {
		Self {
			items: VecDeque::new(),
			queued_bytes: 0,
		}
	}

	fn admit(&mut self, text: String) -> bool {
		if text.is_empty()
			|| text.len() > MAX_ICE_CANDIDATE_BYTES
			|| self.items.len() >= MAX_PENDING_CANDIDATES
			|| self.queued_bytes > CANDIDATE_QUEUE_BYTES.saturating_sub(text.len())
		{
			return false;
		}
		self.queued_bytes += text.len();
		self.items.push_back(text);
		true
	}

	fn release_front(&mut self) {
		if let Some(text) = self.items.pop_front() {
			self.queued_bytes = self.queued_bytes.saturating_sub(text.len());
		}
	}

	fn take_all(&mut self) -> VecDeque<String> {
		self.queued_bytes = 0;
		std::mem::take(&mut self.items)
	}
}

/// The far peer's candidates, relative to its description. WebRTC refuses a
/// candidate until the description it belongs to is set, and signaling carries
/// the two in either order, so candidates that arrive first wait here and
/// `set_remote` adds them once the description lands.
struct RemoteCandidates {
	description_set: bool,
	early: CandidateQueue,
}

struct PeerShared {
	endpoint: Arc<EndpointInner>,
	id: usize,
	/// One admission edge for the asynchronous WebRTC close. Both explicit
	/// connection close and final peer release may arrive, but only the first
	/// starts work owned by the endpoint barrier.
	close_started: AtomicBool,
	/// Weak because the peer handle and its close task own the connection.
	/// Failure publication upgrades it to start the endpoint-owned close task.
	pc: Mutex<Option<Weak<dyn PeerConnection>>>,
	/// Created immediately for an offerer, installed by the event handler for an
	/// answerer. Blocking writers clone it for direct `DataChannel::send`.
	/// Try-writers use the bounded outbound staging queue.
	dc: Mutex<Option<Arc<dyn DataChannel>>>,
	inbound: Mutex<Inbound>,
	/// Signalled whenever a C read frees space in `inbound`, so the channel
	/// poller can resume after pausing at `INBOUND_BUFFER_BOUND`.
	drained: Notify,
	outbound: Mutex<Outbound>,
	/// Signalled when C try-write admits bytes, and when close releases a drain
	/// task waiting for work.
	outbound_ready: Notify,
	/// Signalled when the drain task has handed every admitted packet to WebRTC.
	outbound_sent: Notify,
	/// Whether ICE last reported a working path to the partner.
	partner_reachable: AtomicBool,
	/// Turns true once the peer's close is over, which ends its channel tasks.
	retired: watch::Sender<bool>,
	open: Mutex<OpenGate>,
	/// Locally gathered ICE candidates, serialized as JSON, awaiting the caller
	/// to drain and ferry to the far peer.
	local_candidates: Mutex<CandidateQueue>,
	remote_candidates: Mutex<RemoteCandidates>,
}

impl PeerShared {
	fn new(endpoint: Arc<EndpointInner>, id: usize) -> Self {
		Self {
			endpoint,
			id,
			close_started: AtomicBool::new(false),
			pc: Mutex::new(None),
			dc: Mutex::new(None),
			inbound: Mutex::default(),
			drained: Notify::new(),
			outbound: Mutex::default(),
			outbound_ready: Notify::new(),
			outbound_sent: Notify::new(),
			partner_reachable: AtomicBool::new(false),
			retired: watch::Sender::new(false),
			open: Mutex::default(),
			local_candidates: Mutex::new(CandidateQueue::new()),
			remote_candidates: Mutex::new(RemoteCandidates {
				description_set: false,
				early: CandidateQueue::new(),
			}),
		}
	}
}

/// One shared WebRTC runtime and readiness namespace. Peers retain this inner
/// value so a misuse that releases the endpoint first cannot strand runtime
/// tasks, though the public contract still requires peers to be released first.
struct EndpointInner {
	rt: RuntimeOwner,
	/// Peer handles may release before their asynchronous crate-level close has
	/// completed. This owner survives them and makes endpoint release their one
	/// deterministic completion/failure barrier.
	close_tasks: Arc<TaskBarrier>,
	/// The signaling/raw-peer subscription. Its event stream remains independent
	/// from the generic driver's subscription so neither consumer can steal the
	/// other's wake or readiness record.
	readiness: Arc<Readiness>,
	driver_readiness: Mutex<Option<Arc<Readiness>>>,
	next_peer_id: AtomicUsize,
	/// ICE server records every peer this endpoint creates offers to ICE. Empty
	/// is host candidates only, which reaches a peer on the same host or the same
	/// network and nothing beyond it.
	ice_servers: Vec<RTCIceServer>,
	/// Whether peers offer loopback ICE candidates, which is what connects two
	/// peers on one host with no STUN.
	include_loopback: bool,
}

impl EndpointInner {
	fn runtime(&self) -> &RuntimeOwner {
		&self.rt
	}

	fn signal(&self, subject: usize, events: u32) {
		self.readiness.signal(subject, events);
		if let Ok(slot) = self.driver_readiness.lock()
			&& let Some(readiness) = slot.as_ref()
		{
			readiness.signal(subject, events);
		}
	}

	fn driver_readiness(&self) -> Option<Arc<Readiness>> {
		let mut slot = self.driver_readiness.lock().ok()?;
		if slot.is_none() {
			*slot = Readiness::new();
		}
		slot.clone()
	}
}

/// Copy a borrowed view into an owned string. A zero length is the empty string
/// whatever the pointer, and an oversized length, a null pointer with nonzero
/// length, or invalid UTF-8 answers `None`.
///
/// # Safety
/// When `view.len` is nonzero, `view.ptr` addresses `view.len` readable bytes
/// that nothing modifies during the call.
unsafe fn view_text(view: GlowcapWebrtcStringView, max_len: usize) -> Option<String> {
	if view.len == 0 {
		return Some(String::new());
	}
	if view.len > max_len {
		return None;
	}
	// SAFETY: the `# Safety` contract has `view.ptr` address `view.len` readable bytes that nothing modifies during the
	// call, and `from_utf8` borrows them only until `to_owned` copies.
	std::str::from_utf8(unsafe { caller_slice(view.ptr, view.len) }?)
		.ok()
		.map(str::to_owned)
}

fn ice_url_is_turn(url: &str) -> Option<bool> {
	if starts_with_ascii_ignore_case(url, "stun:") || starts_with_ascii_ignore_case(url, "stuns:") {
		return Some(false);
	}
	if starts_with_ascii_ignore_case(url, "turn:") || starts_with_ascii_ignore_case(url, "turns:") {
		return Some(true);
	}
	None
}

fn starts_with_ascii_ignore_case(value: &str, prefix: &str) -> bool {
	value
		.get(..prefix.len())
		.is_some_and(|head| head.eq_ignore_ascii_case(prefix))
}

/// Copy the configuration's ICE-server records into owned values, or `None` when
/// any count, pointer, or text is refused.
///
/// # Safety
/// When `cfg.ice_server_count` is nonzero, `cfg.ice_servers` addresses that many
/// aligned, readable records. Each record's `urls` addresses `url_count` aligned,
/// readable views, and every view addresses its `len` readable bytes. Nothing
/// modifies any of it during the call.
unsafe fn ice_servers_from_config(cfg: &GlowcapWebrtcEndpointConfig) -> Option<Vec<RTCIceServer>> {
	if cfg.ice_server_count == 0 {
		return Some(Vec::new());
	}
	if cfg.ice_server_count > MAX_ICE_SERVERS {
		return None;
	}
	// SAFETY: the `# Safety` contract has `cfg.ice_servers` address `cfg.ice_server_count` aligned, readable records
	// that nothing modifies during the call, and the count is bounded first.
	let records = unsafe { caller_slice(cfg.ice_servers, cfg.ice_server_count) }?;
	let mut out = Vec::with_capacity(records.len());
	for record in records {
		if record.url_count == 0 || record.url_count > MAX_ICE_URLS_PER_SERVER {
			return None;
		}
		// SAFETY: `record.url_count` is within bounds (checked above); the `# Safety` contract has each record's `urls`
		// address `url_count` aligned, readable views that nothing modifies during the call, and `url_views` is dropped
		// before this function returns.
		let url_views = unsafe { caller_slice(record.urls, record.url_count) }?;
		let mut urls = Vec::with_capacity(url_views.len());
		let mut has_turn = false;
		for url in url_views {
			// SAFETY: `url` is one view from the `urls` array sliced above, and the `# Safety` contract has it address its
			// `len` readable bytes; `view_text` bounds its length, refuses a null pointer with nonzero length, and returns
			// an owned `String`.
			let text = unsafe { view_text(*url, MAX_ICE_URL_BYTES) }?;
			if text.is_empty() {
				return None;
			}
			has_turn |= ice_url_is_turn(&text)?;
			urls.push(text);
		}
		// SAFETY: the `# Safety` contract has `record.username` address its `len` readable bytes; `view_text` bounds its
		// length, refuses a null pointer with nonzero length, and returns an owned `String`.
		let username = unsafe { view_text(record.username, MAX_ICE_CREDENTIAL_BYTES) }?;
		// SAFETY: as the `username` view above, for `record.credential`.
		let credential = unsafe { view_text(record.credential, MAX_ICE_CREDENTIAL_BYTES) }?;
		let has_credentials = !username.is_empty() || !credential.is_empty();
		if (!has_turn && has_credentials) || (has_turn && (username.is_empty() || credential.is_empty())) {
			return None;
		}
		out.push(RTCIceServer {
			urls,
			username,
			credential,
		});
	}
	Some(out)
}

/// Opaque endpoint handle. One resident owns one of these and creates every
/// peer it multiplexes from it.
pub struct GlowcapWebrtcEndpoint {
	inner: Arc<EndpointInner>,
}

/// One WebRTC peer: its shared endpoint, peer connection, the single data
/// channel once it exists, and the buffers the async callbacks feed. Opaque to C.
pub struct GlowcapWebrtcPeer {
	shared: Arc<PeerShared>,
	pc: Arc<dyn PeerConnection>,
}

impl GlowcapWebrtcEndpoint {
	/// Build one endpoint from a caller's configuration: copy its ICE-server
	/// views into owned records, then create the readiness channel and the
	/// runtime every peer shares. `None` when any of the three is refused.
	///
	/// # Safety
	/// `cfg` satisfies the contract of `ice_servers_from_config`.
	unsafe fn from_config(cfg: &GlowcapWebrtcEndpointConfig) -> Option<Box<Self>> {
		// SAFETY: this function's `# Safety` contract lends the whole tree `cfg` describes for this call.
		// `ice_servers_from_config` returns owned `RTCIceServer` values, so nothing borrows it afterward.
		let ice_servers = unsafe { ice_servers_from_config(cfg) }?;
		let readiness = Readiness::new()?;
		let workers = if cfg.worker_threads == 0 {
			WORKER_THREADS
		} else {
			cfg.worker_threads as usize
		};
		let rt = tokio::runtime::Builder::new_multi_thread()
			.worker_threads(workers)
			.thread_name("glowcap-webrtc")
			.enable_all()
			.build()
			.ok()?;
		Some(Box::new(GlowcapWebrtcEndpoint {
			inner: Arc::new(EndpointInner {
				rt: RuntimeOwner::new(rt),
				close_tasks: Arc::new(TaskBarrier::new()),
				readiness,
				driver_readiness: Mutex::new(None),
				next_peer_id: AtomicUsize::new(1),
				ice_servers,
				include_loopback: cfg.include_loopback_candidates != 0,
			}),
		}))
	}
}

/// Create one endpoint: the runtime and readiness namespace shared by all peers
/// a resident multiplexes. Returns null for a null or refused configuration, or
/// if either resource cannot be created.
///
/// # Safety
/// `config` must be null or point to a readable configuration that satisfies the
/// contract of `ice_servers_from_config`: when `ice_server_count` is nonzero,
/// `ice_servers` addresses that many aligned records, each `urls` addresses
/// `url_count` aligned views, and every view addresses its `len` readable bytes,
/// all unmodified during the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn glowcap_webrtc_sidecar_endpoint_new(
	config: *const GlowcapWebrtcEndpointConfig,
) -> *mut GlowcapWebrtcEndpoint {
	catch_unwind(AssertUnwindSafe(|| {
		// SAFETY: this function's `# Safety` contract makes `config` null or readable for the call, and `as_ref` maps
		// null to `None`.
		let cfg = unsafe { config.as_ref() }?;
		// SAFETY: the same contract lends the nested ICE-server arrays `cfg` describes.
		unsafe { GlowcapWebrtcEndpoint::from_config(cfg) }
	}))
	.ok()
	.flatten()
	.map_or(std::ptr::null_mut(), Box::into_raw)
}

/// Borrow the endpoint's readiness fd. It remains valid until endpoint free.
///
/// # Safety
/// `endpoint` must be a live endpoint handle.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn glowcap_webrtc_sidecar_endpoint_readiness_fd(endpoint: *const GlowcapWebrtcEndpoint) -> i32 {
	// SAFETY: the handle contract `borrowed` states.
	unsafe { borrowed(endpoint, -1, |endpoint| endpoint.inner.readiness.reader.as_raw_fd()) }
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
	// Outside the `unsafe` block below, so the caller-buffer projection is still
	// marked where it happens rather than absorbed into the handle's block.
	let drain = |endpoint: &GlowcapWebrtcEndpoint| {
		if out.is_null() || out_cap == 0 {
			return 0;
		}
		// SAFETY: the caller declares `out_cap` aligned, writable records at `out` for the call; the slots are the only
		// reference to them and are dropped when this closure returns.
		let Some(dest) = (unsafe { caller_out(out, out_cap) }) else {
			return ERR as isize;
		};
		endpoint.inner.readiness.drain(dest) as isize
	};
	// SAFETY: the handle contract `borrowed` states.
	unsafe { borrowed(endpoint, ERR as isize, drain) }
}

/// Borrow an independent readiness descriptor for a generic driver provider.
/// The subscription is created lazily so raw-only endpoints pay no second
/// queue. Events published after this call are copied into both subscriptions.
///
/// # Safety
/// `endpoint` must be a live endpoint handle.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn glowcap_webrtc_sidecar_endpoint_driver_readiness_fd(
	endpoint: *const GlowcapWebrtcEndpoint,
) -> i32 {
	// SAFETY: the handle contract `borrowed` states.
	unsafe {
		borrowed(endpoint, -1, |endpoint| {
			endpoint
				.inner
				.driver_readiness()
				.map(|readiness| readiness.reader.as_raw_fd())
				.unwrap_or(-1)
		})
	}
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
	// Outside the `unsafe` block below, so the caller-buffer projection is still
	// marked where it happens rather than absorbed into the handle's block.
	let drain = |endpoint: &GlowcapWebrtcEndpoint| {
		if out.is_null() || out_cap == 0 {
			return 0;
		}
		// SAFETY: the caller declares `out_cap` aligned, writable records at `out` for the call; the slots are the only
		// reference to them and are dropped when this closure returns.
		let Some(dest) = (unsafe { caller_out(out, out_cap) }) else {
			return ERR as isize;
		};
		let readiness = match endpoint.inner.driver_readiness() {
			Some(readiness) => readiness,
			None => return ERR as isize,
		};
		readiness.drain(dest) as isize
	};
	// SAFETY: the handle contract `borrowed` states.
	unsafe { borrowed(endpoint, ERR as isize, drain) }
}

/// Release an endpoint after every peer created from it is released. Waits for
/// those peers' closes and channel tasks, which end within `PEER_CLOSE_TIMEOUT`
/// of each peer's release. Answers `OK`, or `ERR` when a peer's close dropped
/// admitted packets, failed or timed out, or one of its tasks panicked. A peer
/// that is still unreleased has no such bound, and this call waits for it.
///
/// # Safety
/// `endpoint` must be null or an owned endpoint handle not previously freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn glowcap_webrtc_sidecar_endpoint_free(endpoint: *mut GlowcapWebrtcEndpoint) -> i32 {
	// SAFETY: the caller transfers the endpoint after releasing its peers.
	unsafe {
		reclaimed(endpoint, |endpoint| {
			let close_result = endpoint.inner.close_tasks.wait();
			drop(endpoint);
			close_result
		})
	}
}

#[cfg(test)]
mod tests;
