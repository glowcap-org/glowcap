//! Retained-memory policy for one completion-backed relay connection.

const protocol = @import("../../../websocket.zig").client_protocol;
const tcp_keepalive = @import("../../../completion/tcp_keepalive.zig");
const tls_runtime_owner = @import("../../../tls/runtime_owner.zig");

/// Default per-connection storage for one masked WebSocket send. This includes
/// the frame header and payload. Callers may trade a different explicit memory
/// commitment for larger or smaller application chunks.
pub const default_send_staging_bytes: usize = 4096;
pub const minimum_send_staging_bytes: usize =
    protocol.max_header_len + protocol.max_control_payload;

/// A wrapped close or secure send submission can be refused under transient
/// backend pressure. Bound the next wait while one is owed so retry cannot
/// sleep behind work that only the retry itself can admit.
pub const operation_retry_ms: i32 = 50;
/// How long a requested close may spend on its WebSocket and TLS goodbye
/// before the socket is shut down under it. The goodbye is two small writes,
/// which a socket that is being read takes at once. A relay that has stopped
/// reading would otherwise hold those writes, and the connection with them,
/// for as long as it chose.
pub const close_grace_ms: i64 = 1_000;
/// Bound close-resubmission work per loop turn. A mass disconnect under a full
/// platform queue must not turn one poll into an O(all-connections) retry storm.
/// The intrusive FIFO rotates the remaining debt across later turns.
pub const close_retry_batch: usize = 256;

pub const RelayOptions = struct {
    url: []const u8,
    /// Redirect this exact peer-advertised route to `url`. Both URLs must
    /// reach the same registry. Other peer hints are followed normally.
    relay_alias_url: ?[]const u8 = null,
    entropy_seed: [@import("std").Random.DefaultCsprng.secret_seed_length]u8,
    /// Environment-owned async I/O used only for DNS lookup. IP-literal
    /// routes need no resolver. The completion backend races returned
    /// addresses itself. This handle never owns a connect socket.
    resolver_io: ?@import("std").Io = null,
    /// Optional process-owned TLS runtime. Initialization takes one child
    /// lease. The caller retains the Owner as the deterministic final barrier.
    /// Clear relay connections pay no TLS state or runtime lease.
    tls_owner: ?tls_runtime_owner.Owner = null,
    /// Total retained storage for one masked WebSocket frame, including its
    /// header. This is transport staging, never an application or CapTP frame
    /// limit. A relay bounds the WebSocket message it reads and closes a
    /// connection that sends a larger one, so a value above the bound of the
    /// relay at `url` ends every session there.
    send_staging_bytes: usize = default_send_staging_bytes,
    /// Hold a registration at a relay so dialers of `identity` reach this
    /// backend's listener. Without it, `openListener` serves the platform.
    registration: ?Registration = null,
};

/// The key dialers name is the listening Host's, which the listen supplies.
pub const Registration = struct {
    /// The relay's registration endpoint, retained by the backend.
    url: []const u8,
    /// Time one leg may take to connect, secure, and upgrade. A leg still
    /// short of the relay's hold at that point is closed and replaced.
    handshake_ms: i64 = registration_handshake_ms,
    /// TCP keepalive on a leg waiting at the relay. A leg can wait there for
    /// days and nothing above it speaks, so a relay host that vanishes, or a
    /// path that forgets the idle connection, would otherwise leave the
    /// listener unreachable with nothing to end the wait. A leg whose probes
    /// fail is replaced. The setting stays on the connection the leg becomes
    /// unless the Loop applies its own. Null leaves the wait unbounded.
    keepalive: ?tcp_keepalive.Keepalive = registration_keepalive,
};

/// Default keepalive for a waiting registration leg: a dead relay is noticed
/// within a minute, at one probe each half minute of silence.
pub const registration_keepalive: tcp_keepalive.Keepalive = .{ .idle_sec = 30, .interval_sec = 10, .count = 3 };

/// Default time a registration leg may take to reach the relay's hold. A
/// leg spends it on a TCP connect, a TLS handshake, and a WebSocket upgrade.
/// That is a handful of round trips, so a slow path fits with room to spare,
/// and a leg to a relay that stopped answering is still replaced promptly.
pub const registration_handshake_ms: i64 = 10_000;

/// Delay before replacing a registration leg that failed or was refused.
pub const registration_retry_ms: i64 = 100;
/// Promoted registration legs a listener may hold before it accepts them.
/// A full backlog pauses registration rather than growing.
pub const max_unaccepted_registrations = 64;
