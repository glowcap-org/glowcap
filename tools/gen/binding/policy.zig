//! Binding-owned policy constants shared by generated mirrors.
//!
//! These values are not C ABI declarations. They belong here when the bindings
//! share a host-language resource policy that the core and C surface do not own.
//! Each value carries the sentence the generated mirrors print beside it, so
//! the mirrors and this file cannot disagree about what a value bounds.

pub const Policy = struct { value: usize, doc: []const u8 };

pub const unobserved_outcome_cap: Policy = .{ .value = 1024, .doc = "Settled Host vow outcomes retained for a caller that has not awaited yet." };

pub const readiness_drain_cap: Policy = .{ .value = 64, .doc = "Readiness records a binding pulls from a transport endpoint per drain call." };
pub const loop_step_burst: Policy = .{ .value = 16, .doc = "Zero-timeout driver steps a binding runs in one pass before it posts the loop's wake and returns to its reactor, so a loop that never goes idle cannot starve the tasks beside it." };

pub const stream_read_chunk_bytes: Policy = .{ .value = 64 * 1024, .doc = "Bytes one binding-owned byte-stream read asks its language runtime for." };

pub const trace_payload_cap_bytes: Policy = .{ .value = 4096, .doc = "Default message-frame bytes a binding trace producer forwards per event." };

pub const secondary_failure_cap: Policy = .{ .value = 64, .doc = "Exact cleanup and consequence failures retained beside a primary binding error." };

pub const relay_idle_timeout_ms: Policy = .{ .value = 60 * 1000, .doc = "Reference relay idle timeout in milliseconds. Tests override it through GLOWCAP_RELAY_IDLE_MS." };

pub const relay_idle_timeout_max_ms: Policy = .{ .value = 2147483647, .doc = "Longest reference relay idle timeout in milliseconds, the widest delay a JavaScript timer takes, held by all four relays so they accept the same values." };

pub const relay_max_bytes_per_session: Policy = .{ .value = 1024 * 1024 * 1024, .doc = "Bytes relayed over one reference-relay session before the runaway backstop fires." };

pub const relay_read_chunk_bytes: Policy = .{ .value = stream_read_chunk_bytes.value, .doc = "Bytes one reference-relay target-channel read asks its runtime for." };

pub const relay_tcp_dial_timeout_ms: Policy = .{ .value = 5 * 1000, .doc = "Reference relay TCP connect deadline in milliseconds." };

pub const relay_websocket_buffer_bytes: Policy = .{ .value = 16 * 1024, .doc = "Per-connection WebSocket read and write buffer bytes of the standalone Rust relay." };

pub const websocket_message_cap_bytes: Policy = .{ .value = 1024 * 1024, .doc = "Largest WebSocket transport message a binding adapter admits." };

pub const websocket_send_high_water_bytes: Policy = .{ .value = 1024 * 1024, .doc = "WebSocket send buffer waterline before the shared adapter parks another write." };

comptime {
    if (relay_idle_timeout_ms.value > relay_idle_timeout_max_ms.value) {
        @compileError("the default relay idle timeout is longer than a relay timer takes");
    }
    // An adapter sends a write in pieces of the send waterline, and each piece
    // is one message its peer must admit.
    if (websocket_send_high_water_bytes.value > websocket_message_cap_bytes.value) {
        @compileError("a WebSocket adapter's send waterline is larger than the message its peer admits");
    }
}

pub const websocket_drain_poll_ms: Policy = .{ .value = 4, .doc = "Poll interval in milliseconds while a WebSocket send buffer drains." };

pub const browser_channel_close_timeout_ms: Policy = .{ .value = relay_tcp_dial_timeout_ms.value, .doc = "Deadline in milliseconds for observing retirement of an embedder-owned browser channel." };

pub const websocket_close_timeout_ms: Policy = .{ .value = browser_channel_close_timeout_ms.value, .doc = "WebSocket close deadline in milliseconds, the same policy as browser channel retirement." };

pub const behavior_task_cap: Policy = .{ .value = 65_536, .doc = "Async behaviors serving tells that one Host runs at once. At this count it refuses every tell before its behavior runs. Answered calls do not count toward it." };

pub const websocket_inbound_high_water_bytes: Policy = .{ .value = 1024 * 1024, .doc = "Retained inbound WebSocket bytes before the shared adapter closes the channel." };
pub const browser_channel_max_queued_messages: Policy = .{ .value = 256, .doc = "Maximum pending messages per direction in a browser channel adapter." };
