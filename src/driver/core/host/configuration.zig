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
const served = @import("../served.zig");

const Host = host_mod.Host;

/// Construction refusals happen before a Host is published. Embedders decide
/// whether they are process-fatal. The core never makes that policy choice with
/// a panic.
pub const InitError = OptionsError || error{InvalidMemoryLimit};

/// What `Options.validate` refuses.
pub const OptionsError = error{ InvalidHostWorkQuantum, InvalidSessionLimit, InvalidOutboundHighWater };

/// The least room a memory limit keeps between its soft and hard limits, and
/// again above its hard limit, for a Host whose frames are at most
/// `max_frame_bytes`. A frame that starts just under the soft limit is
/// gathered in the session's tail and then copied behind its head and
/// argument views, and both must fit below the hard limit. A release read
/// at the hard limit is copied the same way above it. What serving a frame
/// allocates comes on top, so an embedder sizes the room for its own
/// handlers.
pub fn memoryBandFor(max_frame_bytes: usize) u64 {
    const head = engine.events.inbound_head_budget_bytes + engine.events.head_views_cap * model.view.argument_view_budget_bytes;
    return 2 *| @as(u64, max_frame_bytes) +| head;
}

/// The limits for a Host that may never allocate more than `limit` bytes,
/// with the least room `memoryBandFor` allows above the hard limit and
/// between the soft and hard limits. A `limit` too small to leave any soft
/// limit refuses `error.InvalidMemoryLimit`.
pub fn memoryLimitsUnder(limit: u64, max_frame_bytes: usize) error{InvalidMemoryLimit}!foundation.pressure.Allocator.Limits {
    const room = memoryBandFor(max_frame_bytes);
    if (limit <= 2 *| room) return error.InvalidMemoryLimit;
    return .{ .soft = limit - 2 * room, .hard = limit - room, .limit = limit };
}

/// Whether `memory` keeps the room this frame cap needs in both places.
/// A limit that only counts has room for any frame cap.
pub fn memoryRoomFits(memory: *const foundation.pressure.Allocator, max_frame_bytes: usize) bool {
    if (memory.countsOnly()) return true;
    const room = memoryBandFor(max_frame_bytes);
    return memory.band() >= room and memory.freeingRoom() >= room;
}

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
/// `error.InvalidSessionLimit`, and so does a frame cap that needs more room
/// than the Host's memory limit keeps (`memoryBandFor`). A refused call
/// changes nothing.
pub fn setSessionLimits(
    self: *Host,
    max_frame_bytes: ?usize,
    queue_cap: ?usize,
    outbound_high_water_bytes: ?usize,
    max_retained_sent_answer_bytes: ?u32,
    max_sessions: ?usize,
) error{ ReenteredHost, WrongThread, HostClosing, InvalidSessionLimit, InvalidOutboundHighWater }!void {
    try admission.admitConfigurationMutation(self);
    var next = self.opts;
    if (max_sessions) |cap| next.max_sessions = cap;
    if (max_frame_bytes) |value| next.limits.max_frame_bytes = value;
    if (queue_cap) |value| next.limits.queue_cap = value;
    if (outbound_high_water_bytes) |value| next.outbound_high_water_bytes = value;
    if (max_retained_sent_answer_bytes) |value| next.limits.max_retained_sent_answer_bytes = value;
    next.validate() catch |err| switch (err) {
        // The quantum is not among the fields above, and `init` validated it.
        error.InvalidHostWorkQuantum => unreachable,
        error.InvalidSessionLimit, error.InvalidOutboundHighWater => |refusal| return refusal,
    };
    if (self.memory) |memory| {
        if (!memoryRoomFits(memory, largestFrameCap(self, next.limits.max_frame_bytes))) return error.InvalidSessionLimit;
    }
    self.opts = next;
}

/// The largest frame any open session may send, or `configured` when that is
/// larger.
fn largestFrameCap(self: *const Host, configured: usize) usize {
    var largest = configured;
    var sessions = self.sessions.valueIterator();
    while (sessions.next()) |session| largest = @max(largest, session.*.served.port.peer.limits().max_frame_bytes);
    return largest;
}

/// `memoryLimitsUnder` for this Host: room for the largest frame any of its
/// open sessions may send.
pub fn memoryLimitsFor(self: *const Host, limit: u64) error{InvalidMemoryLimit}!foundation.pressure.Allocator.Limits {
    return memoryLimitsUnder(limit, largestFrameCap(self, self.opts.limits.max_frame_bytes));
}

/// Change the limits of the memory limit this Host was constructed with.
/// Limits out of order, or closer than the frame cap needs (`memoryBandFor`),
/// refuse `error.InvalidMemoryLimit`, and so does a Host with no limit.
/// `pressure.Allocator.Limits.none` is always in order. A
/// `limit` below what the Host has allocated refuses
/// `error.MemoryLimitBelowUse`. A refused call changes nothing. The embedder
/// changes a live Host's limits only here, so the room a frame needs holds.
/// The frame cap is the largest any open session was made with, because a
/// session keeps its cap when the Host's changes.
pub fn setMemoryLimits(
    self: *Host,
    limits: foundation.pressure.Allocator.Limits,
) error{ ReenteredHost, WrongThread, HostClosing, InvalidMemoryLimit, MemoryLimitBelowUse }!void {
    try admission.admitConfigurationMutation(self);
    const memory = self.memory orelse return error.InvalidMemoryLimit;
    const room = memoryBandFor(largestFrameCap(self, self.opts.limits.max_frame_bytes));
    if (!limits.isNone() and (limits.hard -| limits.soft < room or limits.limit -| limits.hard < room)) return error.InvalidMemoryLimit;
    memory.setLimits(limits) catch |err| return switch (err) {
        error.MarksOutOfOrder => error.InvalidMemoryLimit,
        error.MarksBelowUse => error.MemoryLimitBelowUse,
    };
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
