//! The iroh netlayer sidecar (ADR-0021).
//!
//! This staticlib wraps one iroh endpoint behind the narrow C ABI
//! declared in `include/glowcap_iroh_sidecar.h`, emitting
//! `libglowcap_iroh_sidecar.a`. Its only consumer
//! is the Zig sidecar owner, `src/net/transport/iroh/sidecar.zig`. Shape decisions:
//!
//! * Each endpoint owns its own tokio runtime behind the opaque handle, so a
//!   caller needs no async runtime of its own. Evented dial, accept, and stream
//!   I/O surface through one readiness fd. The explicit blocking resident keeps
//!   the few `_blocking` calls. The runtime's thread bill is explicit and
//!   bounded: two worker threads named `glowcap-iroh`.
//! * The caller chooses the endpoint's reachability when it is created, and
//!   nothing is on by default: `REACH_DIRECT` binds relay-less and lookup-less
//!   (dial by id plus explicit address hints), `REACH_DISCOVERY` adds the
//!   number-0 relays and DNS/pkarr discovery so a peer is dialable by id alone
//!   over the public internet, `REACH_DISCOVERY_NO_RELAY` keeps discovery but
//!   drops relays, and `REACH_LOCAL_DISCOVERY` is an in-process address book for
//!   tests and same-process embeddings. Enabling relays or a discovery service
//!   is always the host's explicit decision, never a hidden default.
//! * One bidirectional QUIC stream carries the whole OCapN session. QUIC bi
//!   streams are lazy, the acceptor cannot see the stream until the dialer
//!   writes, which OCapN guarantees, because the dialer sends `op:start-session`
//!   first.
//! * No panic crosses the FFI boundary: every entry point runs under
//!   `catch_unwind` and maps a panic to the function's error return.

#[cfg(test)]
mod accept_test;
mod admission;
mod close;
#[cfg(test)]
mod close_test;
mod conn;
mod connect;
#[cfg(test)]
mod connect_test;
mod constants_gen;
#[cfg(test)]
mod departure_test;
#[cfg(test)]
mod key_agreement_test;
#[cfg(test)]
mod lifecycle_test;
mod nonblocking;
#[cfg(test)]
mod release_test;

use conn::farewell;
use connect::*;
use nonblocking::*;

use std::collections::{BTreeSet, HashMap};
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use std::os::fd::AsRawFd;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::str::FromStr;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, OnceLock};

use iroh::address_lookup::memory::MemoryLookup;
use iroh::endpoint::{ConnectError, Connection, ConnectionError, RecvStream, SendStream, StoppedError, presets};
use iroh::{Endpoint, EndpointAddr, EndpointId, SecretKey};
use tokio::sync::Notify;
use tokio::task::JoinHandle;

use glowcap_sidecar_runtime::{RuntimeOwner, TaskBarrier};

#[path = "../../ffi_handles.rs"]
mod ffi_handles;
use ffi_handles::{borrowed, caller_out, caller_slice, reclaimed};

/// The caller assigns dial ids independently of the endpoint's connection
/// ids. Keep a dial completion separate from I/O on a same-numbered connection.
type Readiness = glowcap_sidecar_runtime::Readiness<GlowcapIrohReadyEvent, { EV_CONNECT | EV_SHUTDOWN }>;

/// The ALPN both glowcap peers negotiate (ADR-0021).
const ALPN: &[u8] = b"ocapn/glowcap/1";

/// Upper bound on a single dial, discovery resolution plus relay/hole-punch
/// setup. A dial that cannot be established within this window terminates with
/// a timed-out code (the Zig resident maps it to `error.TimedOut`). Loopback and
/// in-process dials complete in
/// milliseconds, so this bounds only the public-discovery path, where it keeps a
/// failed dial from hanging a gate or a caller.
const CONNECT_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(30);

/// The connection-level idle timeout when the caller names none. What the
/// setting is for is documented once, on the C ABI's `GlowcapIrohConfig`. This
/// is why the default is what it is.
///
/// iroh sends keep-alives and bounds an individual *path* at fifteen seconds,
/// but leaves the connection-level timeout to its own default, which measured
/// at about thirty-three seconds end to end. Fifteen matches the path bound
/// iroh itself chose rather than inventing a number.
const IDLE_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(15);

/// How often iroh sends a keep-alive by default, mirrored here because the
/// heartbeat has to be chosen against the idle timeout and the two live in
/// different crates. Reading it wrong costs a keep-alive that is too slow for
/// the timeout beside it, so it is stated rather than assumed.
const IROH_HEARTBEAT: std::time::Duration = std::time::Duration::from_secs(5);

/// How long a released connection waits for its partner to acknowledge the last
/// bytes. On the blocking surface `conn_free` itself waits. On the readiness
/// surface `conn_free` returns at once and the writer task waits, so a peer that
/// never restores QUIC flow-control credit cannot strand that task and its
/// bounded batch for the endpoint's remaining lifetime. Endpoint release then allows its connection
/// closes the same bound again to drain, or `SILENT_CLOSE_TIMEOUT` when the
/// endpoint has received no datagram.
const CLOSE_DRAIN_TIMEOUT: std::time::Duration = IDLE_TIMEOUT;

/// Worker threads for one endpoint's runtime when the caller names none. It is a
/// per-endpoint cost, so a process holding many endpoints, or one endpoint
/// holding many connections, should say what it wants instead.
const WORKER_THREADS: usize = 2;

/// One endpoint's configuration, passed by pointer rather than spread across
/// positional arguments.
///
/// Every layer above this one already carries a config object: the Zig
/// resident's `Resident.Config` and the C ABI's `GlowcapIrohConfig`. This is
/// the layer that was still counting arguments, and each new endpoint knob was
/// widening a signature that four call sites and an `extern fn` declaration had
/// to agree on. A struct means the next one is a field.
///
/// Zero means "no opinion" for both timeouts, which is what a caller that fills
/// only `reachability` gets from a zeroed struct.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct GlowcapIrohEndpointConfig {
	/// One of `GLOWCAP_IROH_REACH_*`. Mandatory. An unknown value is refused.
	pub reachability: u32,
	/// Stream-establishment deadline in milliseconds, 0 for the default.
	pub connect_timeout_ms: u64,
	/// How long a connection survives with nothing arriving on it, in
	/// milliseconds, 0 for the default. See `IDLE_TIMEOUT`.
	pub idle_timeout_ms: u64,
	/// Worker threads for this endpoint's runtime. 0 takes `WORKER_THREADS`.
	pub worker_threads: u32,
}

// The vocabulary shared with the Zig resident, which owns it in
// `src/net/transport/iroh/policy.zig` and `sidecar.zig`: the reachability
// postures `REACH_*` a caller chooses explicitly, with no default, `WOULD_BLOCK`
// (the `try_read` and `try_write` sentinel, distinct from `0` for end of stream
// and `-1` for an error), the readiness bits `EV_*` packed into
// `GlowcapIrohReadyEvent.events`, the dial classification `DIAL_*`, and
// `DIAL_TEXT_BYTES`, the bound on the text a failed dial keeps beside its code.
// `zig build gen-iroh-sidecar-constants` writes them into `constants_gen.rs`.
use constants_gen::*;

/// The non-blocking inbound/outbound buffer bound, per connection and direction
/// (ADR-0019's back-pressure policy). A reader that fills the inbound buffer
/// stops reading the QUIC stream until the loop drains it, so a slow consumer
/// applies QUIC flow control to its partner rather than letting the sidecar
/// buffer without limit. A `conn_try_write` admits only the prefix that fits
/// under the outbound bound and returns `WOULD_BLOCK` only when no byte can fit.
/// One largest-admissible CapTP frame fits well within this, so steady traffic
/// never blocks on it.
const NB_BUFFER_BOUND: usize = 1 << 20;

/// The steady per-direction buffer capacity a connection retains once a burst
/// drains. Generated from `steady_outbound_bytes`, the Zig owner of the same
/// burst-frees-on-drain posture.
const NB_STEADY_BYTES: usize = constants_gen::NB_STEADY_BYTES;

/// Cap on one `read_chunk` segment in the reader task. The chunk is a zero-copy
/// borrow of the QUIC reassembly buffer, so the cap costs no memory. The reader
/// further limits every request to the queue's exact remaining budget, keeping
/// `NB_BUFFER_BOUND` an actual bound rather than a threshold with overshoot.
const READ_CHUNK_BYTES: usize = constants_gen::READ_CHUNK_BYTES;

/// Accepted loop connections retained by the sidecar before Zig claims them.
/// This mirrors the Zig backend's accept stash: both producer and consumer
/// queues have the same admission posture.
const ACCEPT_QUEUE_BOUND: usize = constants_gen::ACCEPT_QUEUE_BOUND;

/// Outbound dials retained as Tokio tasks or terminal results until the caller
/// consumes them. A caller controls request ids and completion consumption, so
/// this boundary must refuse admission rather than turn either behavior into an
/// unbounded endpoint-owned task/map queue.
const DIAL_ADMISSION_BOUND: usize = 32;

/// One drained readiness record. `subject` is zero for `EV_ACCEPT` and `EV_SHUTDOWN`, a caller
/// request id for `EV_CONNECT`, and otherwise a stable endpoint-scoped
/// connection id. `#[repr(C)]` keeps the layout in lockstep with
/// `glowcap_iroh_sidecar_ready_event` and the Zig resident's `ReadyEvent`.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct GlowcapIrohReadyEvent {
	subject: usize,
	events: u32,
}

impl From<(usize, u32)> for GlowcapIrohReadyEvent {
	fn from((subject, events): (usize, u32)) -> Self {
		GlowcapIrohReadyEvent { subject, events }
	}
}

/// The process-shared address book backing `REACH_LOCAL_DISCOVERY`. Every
/// endpoint bound in that mode publishes its own `EndpointAddr` here and
/// resolves partners from it, so a dial by endpoint id alone, no relay, no
/// DNS, no caller-supplied address hints, succeeds inside one process. This is
/// the deterministic, infrastructure-free discovery path: it carries the
/// `iroh-session` proof and serves same-process embeddings, never the public
/// internet (that is `REACH_DISCOVERY`).
static LOCAL_BOOK: OnceLock<MemoryLookup> = OnceLock::new();

/// The TLS provider every endpoint binds with: the aws-lc-rs defaults with
/// the hybrid group `X25519MLKEM768` moved to the front. Two glowcap endpoints
/// then agree on keys that stay secret unless X25519 and ML-KEM-768 are both
/// broken. The elliptic-curve groups stay behind it, so an iroh peer that
/// offers only those still connects, as a Goblins vat does.
fn tls_provider() -> Arc<rustls::crypto::CryptoProvider> {
	let mut provider = rustls::crypto::aws_lc_rs::default_provider();
	// A stable sort keeps the provider's own order among the other groups.
	provider
		.kx_groups
		.sort_by_key(|group| group.name() != rustls::NamedGroup::X25519MLKEM768);
	Arc::new(provider)
}

fn local_book() -> &'static MemoryLookup {
	LOCAL_BOOK.get_or_init(MemoryLookup::new)
}

/// The endpoint's directly dialable socket addresses, with wildcard bindings
/// reported in their loopback form so the set is dialable on the local host.
fn dialable_addrs(ep: &Endpoint) -> BTreeSet<SocketAddr> {
	let mut addrs: BTreeSet<SocketAddr> = BTreeSet::new();
	for addr in ep.bound_sockets() {
		let dialable = match addr.ip() {
			IpAddr::V4(ip) if ip.is_unspecified() => SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), addr.port()),
			IpAddr::V6(ip) if ip.is_unspecified() => SocketAddr::new(IpAddr::V6(Ipv6Addr::LOCALHOST), addr.port()),
			_ => addr,
		};
		addrs.insert(dialable);
	}
	for addr in ep.addr().ip_addrs() {
		addrs.insert(*addr);
	}
	addrs
}

/// Publish this endpoint's id and direct addresses into the process-shared
/// address book so a `REACH_LOCAL_DISCOVERY` partner can dial it by id alone.
fn publish_local(ep: &Endpoint) {
	let mut addr = EndpointAddr::new(ep.id());
	for sock in dialable_addrs(ep) {
		addr = addr.with_ip_addr(sock);
	}
	local_book().add_endpoint_info(addr);
}

/// Opaque endpoint handle: the iroh endpoint plus the tokio runtime it runs on.
/// `readiness` and `accept` are lazily created the first time the event-driven
/// scale surface (ADR-0019) is used on this endpoint. An endpoint driven only
/// through the blocking calls never allocates them.
pub struct GlowcapIrohEndpoint {
	/// The deadline every bi-stream establishment on this endpoint rides, the
	/// dial's `connect` + `open_bi` and an accepted connection's handshake +
	/// `accept_bi`, so a partner that stalls cannot hold its place forever.
	/// Configured per endpoint (`connect_timeout_ms`, 0 = the
	/// `CONNECT_TIMEOUT` default).
	connect_timeout: std::time::Duration,
	readiness: OnceLock<Arc<Readiness>>,
	accept: OnceLock<Arc<AcceptState>>,
	/// What the blocking accept has in flight between its bounded waits.
	blocking_accepts: tokio::sync::Mutex<admission::Establishing<()>>,
	dials: OnceLock<Arc<DialState>>,
	/// Terminal ownership for non-blocking writers. Completed tasks retain no
	/// endpoint row. Release waits only on the active count and claims failure.
	writers: Arc<TaskBarrier>,
	next_conn_id: AtomicUsize,
	/// The one close `endpoint_close`, `endpoint_shutdown`, and `endpoint_free`
	/// start or join.
	close: Arc<close::EndpointClose>,
	/// Set by the one shutdown task once release has nothing left to wait for.
	shutdown: OnceLock<Arc<AtomicBool>>,
	// Rust drops fields in declaration order. The endpoint, discovery services,
	// dial registry, and task barriers must all retire before their runtime.
	ep: Endpoint,
	rt: RuntimeOwner,
}

/// Opaque connection handle: one QUIC connection carrying one bidirectional
/// stream. `send` and `recv` are independently locked so the two directions
/// never serialize against each other. They are `Option` because
/// `conn_set_nonblocking` moves the streams out to the reader/writer tasks,
/// after which the blocking calls refuse (the connection is owned by the loop).
/// `nb` holds the non-blocking state once that transition happens.
pub struct GlowcapIrohConn {
	id: usize,
	rt: tokio::runtime::Handle,
	conn: Connection,
	send: Mutex<Option<SendStream>>,
	/// Set once a blocking write succeeds. A connection that wrote nothing has no
	/// bytes for its release to wait on.
	written: AtomicBool,
	recv: Mutex<Option<RecvStream>>,
	/// Serializes the one ownership transition that takes both streams. The
	/// steady read/write path still locks each direction independently.
	nonblocking_transition: Mutex<()>,
	nb: OnceLock<Arc<NbConn>>,
	/// The reader/writer task handles. `conn_free` aborts the reader and detaches
	/// the writer without joining: each task owns only its streams, `Arc<NbConn>`,
	/// and one endpoint writer permit. Connection release stays non-blocking while
	/// the permit gives endpoint release its terminal drain barrier.
	nb_tasks: OnceLock<(JoinHandle<()>, JoinHandle<()>)>,
	/// Endpoint-scoped terminal owner for a writer detached at conn release.
	writers: Arc<TaskBarrier>,
}

impl GlowcapIrohEndpoint {
	/// Bind one endpoint and its private runtime. `secret_seed` is the Ed25519
	/// secret key, or `None` for a fresh random one. `None` when the
	/// reachability is unknown, or the runtime or the UDP sockets cannot be
	/// created. Blocks until the sockets are bound.
	pub(crate) fn bind(secret_seed: Option<[u8; 32]>, config: GlowcapIrohEndpointConfig) -> Option<Box<Self>> {
		let GlowcapIrohEndpointConfig {
			reachability,
			connect_timeout_ms,
			idle_timeout_ms,
			worker_threads,
		} = config;
		let rt = RuntimeOwner::new(
			tokio::runtime::Builder::new_multi_thread()
				.worker_threads(if worker_threads == 0 {
					WORKER_THREADS
				} else {
					worker_threads as usize
				})
				.thread_name("glowcap-iroh")
				.enable_all()
				.build()
				.ok()?,
		);
		// The reachability posture is the whole choice here: `Minimal` binds
		// relay-less and lookup-less, `N0` adds the number-0 relays and DNS/pkarr
		// discovery, `N0DisableRelay` keeps discovery but drops relays, and the
		// local book is an in-process address exchange. The caller picked one.
		let mut builder = match reachability {
			REACH_DIRECT => Endpoint::builder(presets::Minimal),
			REACH_DISCOVERY => Endpoint::builder(presets::N0),
			REACH_DISCOVERY_NO_RELAY => Endpoint::builder(presets::N0DisableRelay),
			REACH_LOCAL_DISCOVERY => Endpoint::builder(presets::Minimal).address_lookup(local_book().clone()),
			_ => return None,
		};
		builder = builder.alpns(vec![ALPN.to_vec()]).crypto_provider(tls_provider());
		// The connection-level idle timeout, which nothing else sets: iroh's own
		// defaults cover keep-alives and the per-path bound, and leave this one
		// to the QUIC stack. It is what decides how long a peer that vanished
		// keeps its place. 0 is the caller declining to choose.
		let idle = if idle_timeout_ms == 0 {
			IDLE_TIMEOUT
		} else {
			std::time::Duration::from_millis(idle_timeout_ms)
		};
		// One session rides the one bidirectional stream its dialer opens. A
		// partner is granted no second stream, no unidirectional stream, and
		// no datagram, because nothing here reads them: QUIC would buffer each
		// up to its window for as long as the connection lives.
		let mut transport = iroh::endpoint::QuicTransportConfig::builder()
			.max_concurrent_bidi_streams(1u32.into())
			.max_concurrent_uni_streams(0u32.into())
			.datagram_receive_buffer_size(None);
		if let Ok(timeout) = iroh::endpoint::IdleTimeout::try_from(idle) {
			// Keep-alives are not a second knob, because the two are one
			// decision. An idle timeout only makes sense if packets are still
			// expected to arrive on a connection nobody is using, and that is
			// what a keep-alive provides. Exposing both would let a caller set
			// a timeout shorter than its own heartbeat and drop connections
			// whose peers are alive and answering.
			//
			// So the caller states the one thing it means, how fast a dead
			// peer should be noticed, and the heartbeat follows it: iroh's
			// five-second default, or a third of the timeout when the caller
			// asked for something tighter. A third leaves two heartbeats free
			// to go missing before a live connection is wrongly declared dead.
			let heartbeat = std::cmp::min(IROH_HEARTBEAT, idle / 3);
			transport = transport.max_idle_timeout(Some(timeout)).keep_alive_interval(heartbeat);
		}
		builder = builder.transport_config(transport.build());
		if let Some(seed) = secret_seed {
			builder = builder.secret_key(SecretKey::from(seed));
		}
		let ep = rt.block_on(builder.bind()).ok()?;
		if reachability == REACH_LOCAL_DISCOVERY {
			publish_local(&ep);
		}
		// 0 keeps the built-in default; any other value is the caller's
		// per-endpoint stream-establishment deadline in milliseconds.
		let connect_timeout = if connect_timeout_ms == 0 {
			CONNECT_TIMEOUT
		} else {
			std::time::Duration::from_millis(connect_timeout_ms)
		};
		Some(Box::new(GlowcapIrohEndpoint {
			connect_timeout,
			readiness: OnceLock::new(),
			accept: OnceLock::new(),
			blocking_accepts: tokio::sync::Mutex::new(admission::Establishing::new()),
			dials: OnceLock::new(),
			writers: Arc::new(TaskBarrier::new()),
			next_conn_id: AtomicUsize::new(1),
			close: Arc::default(),
			shutdown: OnceLock::new(),
			ep,
			rt,
		}))
	}
}

/// Create an endpoint. `secret_seed32` is either null (generate a fresh random
/// endpoint key) or a pointer to 32 bytes of Ed25519 secret key material.
/// `reachability` selects how this endpoint becomes reachable and is mandatory,
/// one of `GLOWCAP_IROH_REACH_*`, with no implicit default. An unknown value
/// returns null. Returns an owned handle (release with
/// `glowcap_iroh_sidecar_endpoint_free`) or null on failure. Blocks until the
/// UDP sockets are bound.
///
/// # Safety
/// `config` must be null or readable. When non-null, `secret_seed32` must
/// address 32 readable bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn glowcap_iroh_sidecar_endpoint_new(
	secret_seed32: *const u8,
	config: *const GlowcapIrohEndpointConfig,
) -> *mut GlowcapIrohEndpoint {
	// SAFETY: this function's `# Safety` contract makes `config` null or readable, and `as_ref` maps null to `None`.
	let Some(&config) = (unsafe { config.as_ref() }) else {
		return std::ptr::null_mut();
	};
	let secret_seed = if secret_seed32.is_null() {
		None
	} else {
		// SAFETY: the same contract makes a non-null `secret_seed32` address 32 readable bytes, and `[u8; 32]` has
		// alignment 1.
		Some(unsafe { secret_seed32.cast::<[u8; 32]>().read() })
	};
	catch_unwind(AssertUnwindSafe(|| GlowcapIrohEndpoint::bind(secret_seed, config)))
		.ok()
		.flatten()
		.map_or(std::ptr::null_mut(), Box::into_raw)
}

/// Return a UTF-8 string's complete byte count, copying it only when the
/// caller's buffer can hold the whole value. A zero-capacity call is a query.
fn write_str(s: &str, out: *mut u8, out_cap: usize) -> isize {
	let bytes = s.as_bytes();
	if bytes.len() <= out_cap {
		// SAFETY: the contract requires `out_cap` writable bytes at `out`, and `bytes.len()` is at most that.
		if let Some(slots) = unsafe { caller_out(out, bytes.len()) } {
			slots.write_copy_of_slice(bytes);
		}
	}
	bytes.len() as isize
}

/// Write the endpoint's id, its Ed25519 public key, the dialable designator,
/// into `out` as lowercase hex (64 bytes; iroh's canonical string form, which
/// its parser accepts alongside base32). Returns the complete byte count and
/// copies only when `out_cap` is large enough. Borrows the handle. Writes no
/// terminator.
///
/// # Safety
/// `ep` must be null or live, and `out` must be writable for `out_cap` bytes
/// when the capacity is nonzero. Null is refused with -1.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn glowcap_iroh_sidecar_endpoint_node_id(
	ep: *const GlowcapIrohEndpoint,
	out: *mut u8,
	out_cap: usize,
) -> isize {
	// SAFETY: the handle contract `borrowed` states.
	unsafe { borrowed(ep, -1, |ep| write_str(&ep.ep.id().to_string(), out, out_cap)) }
}

/// Write the endpoint's directly dialable socket addresses into `out` as a
/// comma-separated UTF-8 list (e.g. `127.0.0.1:5000,[::1]:5001`). Bound
/// wildcard addresses are reported as their loopback form, so the list is
/// dialable on the local host. Concretely discovered addresses are included
/// as-is. This is the hint string a partner passes to either connect surface.
/// Returns the complete byte count and copies only when `out_cap` is large
/// enough. Borrows the handle. Writes no terminator.
///
/// # Safety
/// `ep` must be null or live, and `out` must be writable for `out_cap` bytes
/// when the capacity is nonzero. Null is refused with -1.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn glowcap_iroh_sidecar_endpoint_direct_addrs(
	ep: *const GlowcapIrohEndpoint,
	out: *mut u8,
	out_cap: usize,
) -> isize {
	let write = |ep: &GlowcapIrohEndpoint| {
		let joined = dialable_addrs(&ep.ep)
			.iter()
			.map(|a| a.to_string())
			.collect::<Vec<_>>()
			.join(",");
		write_str(&joined, out, out_cap)
	};
	// SAFETY: the handle contract `borrowed` states.
	unsafe { borrowed(ep, -1, write) }
}

/// Close the endpoint without releasing its handle: an in-flight bounded accept
/// returns null, subsequent dials fail, and queued connection closes are
/// delivered. Idempotent. Borrows the handle. The handle stays valid until
/// `glowcap_iroh_sidecar_endpoint_free`.
///
/// # Safety
/// `ep` must be null or a live endpoint handle.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn glowcap_iroh_sidecar_endpoint_close(ep: *mut GlowcapIrohEndpoint) {
	let close = |ep: &GlowcapIrohEndpoint| {
		if let Some(dials) = ep.dials.get() {
			dials.cancel_all();
		}
		ep.close.start(&ep.ep, ep.rt.handle());
	};
	// SAFETY: the handle contract `borrowed` states. Closing leaves the handle valid.
	unsafe { borrowed(ep, (), close) }
}

/// Do the waiting of `glowcap_iroh_sidecar_endpoint_free` without blocking.
/// The first call cancels the dials in flight and starts one task that runs
/// both of release's waits in release's order, so the endpoint closes only
/// after the writers of released connections have sent their last bytes.
/// Returns `GLOWCAP_IROH_WOULD_BLOCK` (-2) until that
/// task has finished, then 0, and the release that follows a 0 returns without
/// waiting. The task signals `EV_SHUTDOWN` with subject 0 when it finishes.
/// Returns -1 when the readiness channel cannot be created, and nothing has
/// started. Release every connection first, as for release. A failure the
/// waits find is reported by release and not here. Borrows the handle.
///
/// # Safety
/// `ep` must be null or a live endpoint handle.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn glowcap_iroh_sidecar_endpoint_shutdown(ep: *mut GlowcapIrohEndpoint) -> i32 {
	let shutdown = |ep: &GlowcapIrohEndpoint| {
		let Some(readiness) = nonblocking::endpoint_readiness(ep).cloned() else {
			return -1;
		};
		let finished = ep.shutdown.get_or_init(|| {
			if let Some(dials) = ep.dials.get() {
				dials.cancel_all();
			}
			let rt = ep.rt.handle().clone();
			let finished = Arc::new(AtomicBool::new(false));
			let (flag, writers, close, endpoint) =
				(finished.clone(), ep.writers.clone(), ep.close.clone(), ep.ep.clone());
			drop(ep.rt.spawn(async move {
				// The close would cut a writer's last bytes short, so it starts
				// only once they have gone.
				writers.idle().await;
				// tolerant: release reads this same outcome and reports it.
				let _ = close.wait(&endpoint, &rt).await;
				flag.store(true, Ordering::Release);
				readiness.signal(0, EV_SHUTDOWN);
			}));
			finished
		});
		if finished.load(Ordering::Acquire) {
			0
		} else {
			WOULD_BLOCK as i32
		}
	};
	// SAFETY: the handle contract `borrowed` states. Shutdown leaves the handle valid.
	unsafe { borrowed(ep, -1, shutdown) }
}

/// Release an endpoint handle. Blocks through two waits, one after the other,
/// then shuts the runtime down. A close no peer acknowledges in time is not a
/// failure. Free every connection minted from this endpoint first.
///
/// The first wait is for the writers of released connections to send their last
/// bytes. They run together, and each ends within `CLOSE_DRAIN_TIMEOUT` of its
/// connection's release. The second starts the endpoint's close, or joins the
/// one `glowcap_iroh_sidecar_endpoint_close` started, and waits for peers to
/// acknowledge the queued connection closes, for `CLOSE_DRAIN_TIMEOUT` at most.
/// The longest release is therefore those two bounds added together. A release
/// that follows a finished `glowcap_iroh_sidecar_endpoint_shutdown` waits for
/// neither.
///
/// Returns 0 after shutdown, or -1 when teardown, the close, a connection's
/// release, or a writer task panicked. A connection that was lost or whose write
/// failed answers that on its own handle and never fails this release.
///
/// An endpoint that has received no datagram has completed no handshake. It has
/// no writers, and its second wait is only `SILENT_CLOSE_TIMEOUT`, whose
/// documentation states what a peer that heard a dial can be left holding.
///
/// # Safety
/// `ep` must be null or an owned endpoint handle not already freed, every
/// connection minted from it must already have been released, and no other call
/// on it may still be running.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn glowcap_iroh_sidecar_endpoint_free(ep: *mut GlowcapIrohEndpoint) -> i32 {
	// SAFETY: the caller transfers the endpoint after all connections are released and all other calls have returned.
	unsafe {
		reclaimed(ep, |handle| {
			if let Some(dials) = handle.dials.get() {
				dials.cancel_all();
			}
			let writer_result = handle.writers.wait();
			let close_result = handle.rt.block_on(handle.close.wait(&handle.ep, handle.rt.handle()));
			// RuntimeOwner is safe to drop even when this C call originated inside an
			// unrelated Tokio runtime.
			drop(handle);
			writer_result.and(close_result)
		})
	}
}

#[cfg(test)]
mod tests;
