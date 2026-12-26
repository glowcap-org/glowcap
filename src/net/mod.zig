//! Where glowcap meets a real byte stream.
//!
//! The protocol core (foundation, model, codec, session, engine) is synchronous
//! and does no I/O. This layer is where a host's `std.Io` drives an `engine.Peer`
//! over a live stream. `Connection` unwraps the byte-stream envelope, applies each
//! body as one whole frame, and writes outbound frames through the same envelope.
//! It is not part of the core. `net` and the driver adapters own `std.Io`.
//!
//! ## Bring your own transport (ADR-0012)
//!
//! A stream transport gives glowcap a `*std.Io.Reader` and `*std.Io.Writer`.
//! `pumpOver` uses that pair for one peer step, and the `FrameStream` family
//! reads and writes one outer-framed codec frame at a time. Any transport that
//! can provide those interfaces can drive a peer here: TCP, TLS or Unix streams
//! over `std.Io`, or an in-memory pipe. The residents live under `transport/`.
//! `tcp` is one such resident, not a requirement of the protocol core.
//!
//! A transport that is not a blocking `std.Io` stream, such as a callback or
//! datagram API, drives the peer directly: `frame_stream.drainWholeFrames` for
//! enveloped byte chunks, `frame_stream.applyPacket` for a transport that keeps
//! message boundaries, and `takeOutbound` for what to write. That is also how
//! a language binding runs a Host session over its own async sockets through
//! the byte-fed C Host ABI.
//!
//! ## High-fan-out completion loop
//!
//! The `completion/` directory is a portable, direction-neutral `Loop` that
//! multiplexes many connections on one thread. It drives the same peer
//! stream-input and outbound-frame APIs from completion events and touches no
//! `std.Io`. It is generic over a platform backend: Linux prefers io_uring and
//! falls back to epoll when the host cannot support it. Darwin uses kqueue.
//! A Windows IOCP backend is not implemented. `TcpLoop` is the portable loop
//! already bound to the host platform Backend plus `tcp.DialResolver`.

const codec = @import("codec");
const connection = @import("connection.zig");
const frame_stream = @import("frame_stream.zig");
const loop_mod = @import("completion/loop.zig");

pub const Connection = connection.Connection;
pub const ConnectionCloseProgress = connection.CloseProgress;
pub const WaitInterest = connection.WaitInterest;
pub const Progress = connection.Progress;
pub const pumpOver = connection.pumpOver;
pub const waitAnyReadable = connection.waitAnyReadable;
pub const waitAny = connection.waitAny;
pub const waitAnyDescriptor = connection.waitAnyDescriptor;
pub const WaitAnyError = connection.WaitAnyError;
pub const WaitError = connection.WaitError;
pub const classifyApplyError = connection.classifyApplyError;

pub const FrameStream = frame_stream.FrameStream;
/// Where stream bytes wait when they have arrived but do not yet make a whole
/// frame. Shared with the byte-fed host tier as `foundation.Spill`. At this tier
/// it is the bounded overflow behind a read buffer (ADR-0012).
pub const Spill = frame_stream.Spill;
/// What a drained spill keeps here: nothing. See `frame_stream.spill_retain_bytes`.
pub const spill_retain_bytes = frame_stream.spill_retain_bytes;
/// Fill a spill from a `std.Io.Reader`, the reader-shaped half of
/// `Spill.absorbBytes` that `foundation` cannot hold because it is core.
pub const absorbFrom = frame_stream.absorbFrom;
pub const readFrameFrom = frame_stream.readFrameFrom;
/// The stream door a readiness or completion loop drives: apply every whole
/// envelope in a chunk to a peer and park the partial tail in the spill.
pub const drainWholeFrames = frame_stream.drainWholeFrames;
pub const DrainVerdict = frame_stream.DrainVerdict;
/// The packet door for a transport that keeps message boundaries.
pub const applyPacket = frame_stream.applyPacket;
/// One envelope off a borrowed prefix, for a caller that keeps its own buffer.
pub const recvOuterPrefix = frame_stream.recvOuterPrefix;
pub const RecvStream = frame_stream.RecvStream;
pub const writeFrameTo = frame_stream.writeFrameTo;
pub const writeFrameBytes = frame_stream.writeFrameBytes;
pub const appendFrameBytes = frame_stream.appendFrameBytes;
pub const outerPrefix = frame_stream.outerPrefix;
pub const frameShape = codec.dispatch.frameShape;

/// The one monotonic elapsed-time source for every adapter deadline. See
/// `clock.zig`.
pub const clock = @import("clock.zig");

/// The shared `poll(2)` wait for residents, readiness backends, and the driver.
pub const poll = @import("poll.zig");

/// Transport-neutral TLS engine state and buffer-ownership contract. Concrete
/// engines live at the adapter edge. TCP remains a raw byte transport.
pub const tls = struct {
    pub const engine = @import("tls/engine.zig");
    pub const pollable_stream = @import("tls/pollable_stream.zig");
    pub const runtime = @import("tls/runtime.zig");
    pub const runtime_owner = @import("tls/runtime_owner.zig");
    pub const transform = @import("tls/transform.zig");
};

/// The Zig TCP transport provider and its `plain`, `keyed`, and `noise`
/// profiles. The namespace owns their shared socket realization and fixed
/// provider composition. Drivers consume it without enumerating the profiles.
pub const tcp = @import("transport/tcp.zig");

/// The `onion` netlayer, the one transport symbol the OCapN draft standardizes:
/// the two headless byte helpers (SOCKS5 out, the Tor control protocol for
/// hosting), the streams that carry them, and the resident that dials and accepts
/// over the netlayer contract (ADR-0042). Reached through a Tor daemon the
/// deployment runs. Glowcap starts none.
pub const onion = @import("transport/onion/mod.zig");

/// The socket library: raw OS socket + stream plumbing beneath a netlayer,
/// gathered behind one name so a resident never reaches into `completion/` or a
/// sibling for it. See `socket.zig`.
pub const socket = @import("socket.zig");
/// Whether a listener's accept waits for an arrival or takes only a queued one.
pub const AcceptMode = @import("accept_gate.zig").AcceptMode;
/// Nonblocking socket calls behind the TCP completion backend, one body per
/// OS, for a bench or probe that drives a socket without a loop above it.
pub const socket_tcp = @import("completion/socket_tcp.zig");

/// Short-critical-section spin-lock for adapter-level synchronization. The
/// sans-io core bans `std.atomic`. Net and transport C-ABI adapters share this
/// home. See `sync.zig`.
pub const sync = @import("sync.zig");

/// The cross-thread wake channel: a nonblocking socketpair a waiting thread
/// polls (or arms a completion recv on) and any thread nudges. `WouldBlock` is
/// explicit coalesced success. Every other write or drain fault is returned
/// and first-failure latched by owners under ADR-0035. The off-turn settle
/// mailbox rides it (ADR-0014). See `wake_channel.zig`.
pub const wake_channel = @import("wake_channel.zig");
pub const operation_owner = @import("operation_owner.zig");
pub const OperationOwner = operation_owner.OperationOwner;
pub const CancelableOperation = operation_owner.CancelableOperation;
pub const OperationLatch = operation_owner.OperationLatch;
pub const TransportOperationCompletion = @import("transport/operation_completion.zig").Completion;

/// Opt-in TCP keepalive (idle/interval/count). One public door: the socket
/// library. NAT hold-open / dead-remote-host reclaim, not orphan-process
/// reaping. See `socket.Keepalive`.
pub const Keepalive = socket.Keepalive;

/// The in-process netlayer (`inproc`): a second resident behind the same
/// contract, with no sockets. It proves the contract is transport-general rather
/// than socket-shaped, and gives tests a full OCapN conversation in one process.
/// See `transport/inproc.zig`.
pub const inproc = @import("transport/inproc.zig");

/// `inproc` as a completion adapter (ADR-0018): bounded in-process pipes behind
/// the completion backend contract, beside the blocking resident above.
pub const inproc_completion = @import("transport/inproc/completion.zig");
pub const external_completion = @import("transport/external/completion.zig");
pub const completion_resident = @import("completion_resident.zig");
/// Every first-party stream symbol on one completion backend, as one
/// HostRuntime resident. Empty off the supported platforms.
pub const StreamStack = if (@import("builtin").target.os.tag == .linux or @import("builtin").target.os.tag.isDarwin())
    @import("stream_resident.zig").Stack(Backend)
else
    struct {};

/// The relay provider and its `keyed-relay` and `noise-relay` profiles. One
/// configured package owns both realizations, including locator construction,
/// WebSocket rendezvous, registration, and readiness.
pub const relay = @import("transport/relay.zig");

/// Sans-I/O RFC 6455 client protocol machinery shared by relay transports.
/// Relay implementations import the leaf by relative path to avoid a
/// `net` -> `relay` -> `net` cycle. Consumers reach it here.
pub const websocket = @import("websocket.zig");

/// Shared `std.Io` Reader/Writer scaffolding for byte-source residents
/// (inproc, iroh). Pub because the out-of-graph iroh resident is its own
/// module root under `transport/` and cannot `@import("../stream_shim.zig")`
/// because that path sits outside its module directory (ADR-0011).
pub const stream_shim = @import("stream_shim.zig");

/// The per-connection stream contract every stream resident realizes, as its
/// own named namespace: `net.netlayer.Netlayer` is a transport behind a
/// runtime vtable, and `net.netlayer.resolve` dispatches a transport symbol
/// against a `[]const Netlayer`. `net.netlayer.Listener` is the listener a
/// netlayer yields. Providers compose related realizations into one slice.
/// `net.tcp.Provider`, for example, owns plain, keyed, and sealed TCP.
/// `driver.HostRuntime` realizes stream symbols through `StreamStack`
/// instead (ADR-0018). `netlayer.zig` names who stands on this contract. The
/// OCapN concept itself, the locator and its `transport` symbol, lives in
/// `model`. This is only its I/O realization.
pub const netlayer = @import("netlayer.zig");
pub const OperationOptions = netlayer.OperationOptions;
pub const DialOrigin = netlayer.DialOrigin;

/// The multiplexed-resident contract (ADR-0024): a transport that multiplexes
/// its connections behind one readiness descriptor, the iroh and WebRTC
/// shape, as a runtime vtable a `driver.HostRuntime` hosts beside its
/// per-descriptor wires.
pub const multiplexed_resident = @import("multiplexed_resident.zig");
pub const MultiplexedResident = multiplexed_resident.MultiplexedResident;
pub const MultiplexedDialRawStartOutcome = multiplexed_resident.RawDialStartOutcome;
pub const MultiplexedDialRawFinishOutcome = multiplexed_resident.RawDialFinishOutcome;
pub const MultiplexedExternalClaimRawOutcome = multiplexed_resident.RawExternalClaimOutcome;

/// The aggregate readiness set (ADR-0024): every descriptor a poll-shaped
/// HostRuntime waits on, mirrored into one kernel set whose own fd an embedder
/// parks on.
pub const readiness = @import("readiness.zig");
pub const ReadySet = readiness.ReadySet;

/// The portable completion-loop server, generic over its platform backend. The
/// connection orchestration is OS-neutral. The platform completion primitive is a
/// `Backend` it is parameterized over. See `completion/loop.zig`.
pub const completion = loop_mod;
/// Stable phase and exact causal chain reported by transport carriers. The
/// owning operation supplies lifecycle identity when it projects this fact.
pub const carrier_failure = @import("carrier_failure.zig");

/// The io_uring completion backend (Linux). Empty off Linux so other builds stay
/// clean. It implements the `completion` backend interface and is reached
/// through `Loop` below.
const uring = if (@import("builtin").target.os.tag == .linux) @import("completion/uring.zig") else struct {};
const linux_completion = if (@import("builtin").target.os.tag == .linux) @import("completion/linux.zig") else struct {};
pub const linux_completion_white_box = if (@import("builtin").is_test and @import("builtin").target.os.tag == .linux)
    linux_completion.white_box
else
    struct {};
const epoll = if (@import("builtin").target.os.tag == .linux) @import("completion/epoll.zig") else struct {};
pub const epoll_white_box = if (@import("builtin").is_test and @import("builtin").target.os.tag == .linux)
    epoll.white_box
else
    struct {};
/// Test-only access to Linux backend invariants. Empty in production builds.
pub const uring_white_box = if (@import("builtin").is_test and @import("builtin").target.os.tag == .linux)
    uring.white_box
else
    struct {};

/// The kqueue completion backend (Darwin). Empty off Darwin. It implements
/// the same `completion` backend interface, bridging kqueue's readiness model to
/// the completion-shaped backend interface, and is reached through `Loop`
/// below. A Windows (IOCP) backend is not implemented.
const kqueue = if (@import("builtin").target.os.tag.isDarwin()) @import("completion/kqueue.zig") else struct {};
pub const kqueue_white_box = if (@import("builtin").is_test and @import("builtin").target.os.tag.isDarwin())
    kqueue.white_box
else
    struct {};

/// The ready-to-use TCP completion loop for the host platform: the portable
/// `completion.Loop` over the platform Backend plus `tcp.DialResolver` (OCapN
/// locator into `IpAddress`). Linux selects io_uring or epoll, Darwin uses
/// kqueue, and any other platform gets an empty struct. Named `TcpLoop` so it is not
/// confused with the generic `completion.Loop(Backend, DialResolver)`.
pub const TcpLoop = if (@import("builtin").target.os.tag == .linux)
    completion.Loop(linux_completion.Backend, tcp.DialResolver)
else if (@import("builtin").target.os.tag.isDarwin())
    completion.Loop(kqueue.Backend, tcp.DialResolver)
else
    struct {};

/// The host platform's completion `Backend` (runtime-selected io_uring/epoll on
/// Linux, kqueue on macOS/BSD), the type `TcpLoop` is bound over. Exposed so an embedder that
/// needs a non-`tcp.DialResolver` locator grammar can bind its own
/// `completion.Loop(net.Backend, CustomDialResolver)` without re-declaring the
/// per-OS backend selection. The OCapN conformance harness does exactly that
/// (`conformance/ocapn-conformance/glowcap_peer.zig`), binding a locator whose
/// address lives in the locator hints. `Backend.initWithListenerIp4` selects a
/// Zig listener interface before the value is moved into `TcpLoop`. The
/// ordinary constructor defaults to loopback. An empty struct off
/// the supported platforms.
pub const Backend = if (@import("builtin").target.os.tag == .linux)
    linux_completion.Backend
else if (@import("builtin").target.os.tag.isDarwin())
    kqueue.Backend
else
    struct {};

/// Linux completion implementation chosen for a concrete Zig loop,
/// including the exact reason epoll replaced the preferred io_uring backend.
/// The TCP, onion, keyed-relay, Noise, and iroh loop backends all preserve this
/// status through their adapter layers. Applications decide how to present it.
/// The library never writes unsolicited startup output. Empty off Linux.
pub const TcpBackendStatus = if (@import("builtin").target.os.tag == .linux)
    linux_completion.Status
else
    struct {};
pub const TcpBackendFallbackReason = if (@import("builtin").target.os.tag == .linux)
    linux_completion.FallbackReason
else
    enum {};

/// Return the selected Linux TCP backend for a TCP, onion, keyed-relay, Noise,
/// or iroh completion loop. Empty off Linux.
pub fn tcpBackendStatus(loop: anytype) TcpBackendStatus {
    if (comptime @import("builtin").target.os.tag == .linux) {
        return loop.backend.tcpBackendStatus();
    } else {
        return emptyTcpBackendStatus(loop);
    }
}

fn emptyTcpBackendStatus(_: anytype) TcpBackendStatus {
    return .{};
}

/// The host platform backend wrapped with Zig onion dials and onion-service
/// publication (ADR-0042). Construct `Backend`, move it into
/// `OnionBackend.initOnion` with the deployment's Tor endpoints, then pass the
/// result to `OnionLoop.initWithBackend`.
pub const OnionBackend = if (@import("builtin").target.os.tag == .linux or @import("builtin").target.os.tag.isDarwin())
    onion.completion.CompletionBackend(Backend)
else
    struct {};

/// The dial resolver paired with `OnionBackend`: `onion` designators become
/// SOCKS targets while the platform resolver continues to own TCP designators.
pub const OnionDialResolver = if (@import("builtin").target.os.tag == .linux or @import("builtin").target.os.tag.isDarwin())
    onion.completion.DialResolver(tcp.DialResolver, Backend)
else
    struct {};

/// The ready-to-use Zig onion completion loop. An embedder that dials or
/// listens on `onion` locators without the driver drives this loop. Tor
/// conversations stay in `OnionBackend`. `completion.Loop` remains
/// transport-blind.
pub const OnionLoop = if (@import("builtin").target.os.tag == .linux or @import("builtin").target.os.tag.isDarwin())
    completion.Loop(OnionBackend, OnionDialResolver)
else
    struct {};

/// The host platform backend wrapped with Zig keyed-relay outbound dials.
/// TCP accept/dial still ride the platform backend directly. `keyed-relay`
/// dials are evented WebSocket client legs to a configured relay. Use
/// `initWithBackend` with `relay.CompletionBackend(Backend).initWithRelay`
/// when constructing the loop so the relay URL, WebSocket entropy, and optional
/// send-staging commitment are explicit deployment state.
pub const KeyedRelayBackend = if (@import("builtin").target.os.tag == .linux or @import("builtin").target.os.tag.isDarwin())
    relay.CompletionBackend(Backend)
else
    struct {};

/// A completion loop whose locator grammar includes `tcp`, `keyed-tcp`, and
/// outbound `keyed-relay`.
pub const KeyedRelayLoop = if (@import("builtin").target.os.tag == .linux or @import("builtin").target.os.tag.isDarwin())
    completion.Loop(KeyedRelayBackend, relay.DialResolver)
else
    struct {};
