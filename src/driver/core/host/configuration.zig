//! Host construction and future-session configuration vocabulary.
//!
//! Options describe one Host and the peers it will mint. The Host remains the
//! state aggregate. This owner holds the configuration shape and the one
//! admitted mutation that updates only future sessions.

const std = @import("std");
const actors = @import("actors");
const foundation = @import("foundation");

const model = @import("model");
const engine = @import("engine");

const host_mod = @import("../host.zig");
const capability = @import("../capability.zig");
const admission = @import("admission.zig");
const memory_limits = @import("memory/limits.zig");
const served = @import("../served.zig");
const vocab = @import("../vocab.zig");

const Host = host_mod.Host;

/// Construction refusals happen before a Host is published. Embedders decide
/// whether they are process-fatal. The core never makes that policy choice with
/// a panic.
pub const InitError = OptionsError || error{InvalidMemoryLimit};

/// What `Options.validate` refuses.
pub const OptionsError = error{ InvalidHostWorkQuantum, InvalidSessionLimit, InvalidOutboundHighWater, InvalidMemoryPatience };

/// Live sessions a Host holds by default. A shell lives from mint to close,
/// so this bounds the memory partners can hold open together.
pub const default_max_sessions: usize = 1024;

pub const Options = struct {
    pub const ThreadPolicy = union(enum) {
        /// The embedder guarantees single-threaded access without a runtime check.
        unchecked,
        /// The first admitted verb claims the Host. Other threads are refused.
        checked: foundation.thread_affinity.Reader,
    };

    /// Full CapTP session limits applied to every minted peer (ADR-0030).
    /// Defaults match `session.SessionLimits{}`, including the 1 MiB
    /// `max_frame_bytes` the driver C ABI publishes as
    /// `GLOWCAP_DEFAULT_FRAME_CAP`. The completion loop's read buffers come
    /// from a shared 16 KiB pool (ADR-0019), not from `max_frame_bytes`, so
    /// raising the admission cap costs no per-session memory.
    limits: engine.SessionLimits = .{},
    /// Verify the partner's `op:start-session` signature. This is the secure
    /// default a real peer keeps.
    verify_partner: bool = true,
    /// The wire grammar this host *prefers*. What a given session speaks is
    /// settled with its partner, not imposed from here (ADR-0001), so two ends
    /// need not be configured alike: a partner that cannot follow settles this
    /// axis back to the baseline on its own session and every other session
    /// keeps the preference.
    codec: model.CodecId = model.Preference.default_offer.codec,
    /// The CapTP profile this host prefers, beside the codec above. The two are
    /// one decision rather than two knobs, and both default to
    /// `model.Preference.default_offer`.
    ///
    /// `next` is a wire difference rather than a label: V1.0 has no Zig
    /// `op:resolve`, so an answer settles through a `resolve_me_desc` callback
    /// there and through a resolve on `next`. A hello states this preference in
    /// its locator hints and the two sides settle from the pair, so a host may
    /// prefer `next` and still hold baseline sessions with peers that do not.
    captp_version: model.CaptpVersion = model.Preference.default_offer.captp_version,
    /// Optional CapTP features this host offers. Defaults to
    /// `model.Preference.default_offer.features`. Each session intersects this
    /// set with the partner's offer at handshake. A peer with no Glowcap
    /// feature hint gets the baseline compatibility set, which keeps outbound
    /// `op:untag` disabled without changing the session's OCapN version.
    features: model.FeatureSet = model.Preference.default_offer.features,
    /// Per-session amplification cap. A session that still has local work
    /// after this many turns is condemned, so one partner that keeps its
    /// calls amplifying cannot starve the others sharing this Host's Vat. It
    /// is not the Host scheduler quantum. `null` turns the cap off, which is
    /// safe only when every partner is trusted.
    local_turn_budget: ?usize = served.default_loop_local_turn_budget,
    /// Host-wide cap on live session shells, dialed and accepted alike. A mint
    /// at the cap is refused `SessionLimitReached` and nothing is reserved.
    /// Zero is refused at construction. `null` turns the cap off, which is
    /// safe only when every partner is trusted.
    max_sessions: ?usize = default_max_sessions,
    /// How long a session's input may stay refused for memory, with none of
    /// its frames read, before the Host can close one session, in
    /// milliseconds on the clock `Host.progressMemory` is given.
    /// A long wait keeps every session and serves calls late. A short one
    /// ends a session sooner, so the others are served sooner. Zero is
    /// refused, because a wait of no time ends a session for input the
    /// Host was about to read. It applies only under a memory limit.
    memory_patience_ms: u32 = vocab.transport_close_ms,
    /// How many bytes a session may hold and still have its new calls read
    /// while the Host refuses new work. Such a call is read when it and a
    /// reply as large as a frame fit under the hard limit, so one session
    /// that fills the Host does not make a quiet one wait. Input it has
    /// waiting does not count. Zero gives no session that room. It applies only under a memory limit.
    memory_session_floor_bytes: u32 = 0,
    /// Host-wide release-on-drop setting (ADR-0025): whether a far capability
    /// a binding projects to its application releases its Host retain when
    /// the language's scope end for that value is observed. The core stores
    /// and reports it through `Host.releaseOnDrop` and
    /// `Host.setReleaseOnDrop` and attaches no behavior to it. A binding whose
    /// release rides a finalizer passes false and keeps its per-session
    /// opt-in.
    release_on_drop: bool = true,
    /// Host-wide resumable work quantum. Every quantum round-robins dirty
    /// sessions, Node effects, and handoff notifications, requeueing
    /// continuation work at the FIFO tail, and a `resume_work` action carries
    /// the rest into the next drain. Zero is refused at construction: a Host
    /// always yields, so one hot session cannot hold the pump.
    host_work_quantum: usize = 64,
    /// Optional core issuer for capability ids projected without their
    /// Registry pointer. Zig `Ref` equality carries that pointer and leaves
    /// this null.
    capability_id_issuer: ?capability.IdIssuer = null,
    /// Retained outbound-work waterline for one byte-fed session. A producer
    /// that starts below it commits atomically and may cross it by one bounded
    /// operation. The next host-driving producer refuses `OutboundBackpressure`
    /// until frames drain. Null derives from `max_frame_bytes`. Zero is
    /// refused at construction.
    outbound_high_water_bytes: ?usize = null,
    /// Every embedder chooses its thread-ownership policy. The core reads no
    /// threads. Checked owners supply a reader. HostRuntime and the OS C Host
    /// use the shared OS reader. Unchecked owners enforce confinement themselves.
    thread_policy: ThreadPolicy,

    /// Default session options with an explicit thread policy and frame cap.
    pub fn init(thread_policy: ThreadPolicy, cap: usize) Options {
        var options: Options = .{ .thread_policy = thread_policy };
        options.limits.max_frame_bytes = cap;
        return options;
    }

    /// Refuse zero for the bounds that would then admit no session, frame, or
    /// work at all. Construction and the limit setter both ask here, so a
    /// Host never holds one of them at zero.
    pub fn validate(self: Options) OptionsError!void {
        if (self.host_work_quantum == 0) return error.InvalidHostWorkQuantum;
        if (self.max_sessions == 0 or self.limits.max_frame_bytes == 0 or self.limits.queue_cap == 0 or
            self.limits.max_retained_sent_answer_bytes == 0)
            return error.InvalidSessionLimit;
        if (self.outbound_high_water_bytes == 0) return error.InvalidOutboundHighWater;
        try validateMemoryPatience(self.memory_patience_ms);
    }

    pub fn validateMemoryPatience(ms: u32) error{InvalidMemoryPatience}!void {
        if (ms == 0) return error.InvalidMemoryPatience;
    }

    /// Admission cap shortcut (`limits.max_frame_bytes`).
    pub fn frameCap(self: Options) usize {
        return self.limits.max_frame_bytes;
    }

    pub fn outboundHighWaterBytes(self: Options) usize {
        return self.outbound_high_water_bytes orelse
            std.math.mul(usize, self.limits.max_frame_bytes, 2) catch std.math.maxInt(usize);
    }
};

/// The Host-wide release-on-drop setting (ADR-0025), read by the binding that
/// projects a far capability.
pub fn releaseOnDrop(self: *const Host) bool {
    return self.opts.release_on_drop;
}

/// Change the release-on-drop setting for values projected after this call.
/// Admitted like every other configuration mutation: on the owning thread,
/// outside a callback, before close.
pub fn setReleaseOnDrop(self: *Host, enabled: bool) error{ ReenteredHost, WrongThread, HostClosing }!void {
    try admission.admitConfigurationMutation(self);
    self.opts.release_on_drop = enabled;
}

/// Override selective session limits before minting peers (ADR-0008). `null`
/// leaves that field unchanged. Already-open sessions keep the limits they
/// were minted with. `max_sessions` is the Host-wide cap and takes effect at
/// the next mint. A zero outbound high water refuses
/// `error.InvalidOutboundHighWater`. Any other zero refuses
/// `error.InvalidSessionLimit`. A frame cap that needs more room than the
/// Host's memory limit keeps (`memoryBandFor`) refuses
/// `error.InvalidMemoryLimit`, as it does at construction. A refused call
/// changes nothing.
pub fn setSessionLimits(
    self: *Host,
    max_frame_bytes: ?usize,
    queue_cap: ?usize,
    outbound_high_water_bytes: ?usize,
    max_retained_sent_answer_bytes: ?u32,
    max_sessions: ?usize,
) error{ ReenteredHost, WrongThread, HostClosing, InvalidSessionLimit, InvalidOutboundHighWater, InvalidMemoryLimit }!void {
    try admission.admitConfigurationMutation(self);
    var next = self.opts;
    if (max_sessions) |cap| next.max_sessions = cap;
    if (max_frame_bytes) |value| next.limits.max_frame_bytes = value;
    if (queue_cap) |value| next.limits.queue_cap = value;
    if (outbound_high_water_bytes) |value| next.outbound_high_water_bytes = value;
    if (max_retained_sent_answer_bytes) |value| next.limits.max_retained_sent_answer_bytes = value;
    next.validate() catch |err| switch (err) {
        // Neither is among the fields above. `init` validated both, and the
        // one setter of the wait refuses zero.
        error.InvalidHostWorkQuantum, error.InvalidMemoryPatience => unreachable,
        error.InvalidSessionLimit, error.InvalidOutboundHighWater => |refusal| return refusal,
    };
    if (self.memory) |memory| {
        const cap = memory_limits.largestFrameCap(self, next.limits.max_frame_bytes);
        if (!memory_limits.roomFits(memory.limitsNow(), cap)) return error.InvalidMemoryLimit;
        self.memory_state.frame_cap_bound = cap;
    }
    self.opts = next;
}

/// Configure the Vat's independent per-ingress queue budget at bootstrap,
/// before any session or eventual send. Bounds include message spines and
/// queue rows, not just application bytes. Backing remains demand allocated.
pub fn setIngressLimits(self: *Host, limits: actors.QueueLimits) error{ ReenteredHost, WrongThread, HostClosing, InvalidArgument, HostNotQuiescent }!void {
    try admission.admitConfigurationMutation(self);
    if (limits.max_pending_turns == 0 or limits.max_chunk_bytes == 0 or
        limits.max_chunk_bytes > limits.max_pending_bytes) return error.InvalidArgument;
    if (self.vat.ingresses.rowCount() != 0 or !self.vow_ids.untouched() or !self.vat.vow_ids.untouched())
        return error.HostNotQuiescent;
    self.vat.queue_limits = limits;
}
