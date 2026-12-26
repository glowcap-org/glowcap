//! Resource bounds a session enforces against its partner.
//!
//! These are loud caps: crossing one refuses the transition with a typed error
//! instead of silently clamping state. Most are enforced by `Session`,
//! `max_local_deliveries` is enforced by the engine drain that spends it.

/// Default inbound frame cap (1 MiB). SessionLimits uses this for
/// `max_frame_bytes`. The driver C ABI publishes the same value as
/// `GLOWCAP_DEFAULT_FRAME_CAP`, and docs quote it through a value marker, so
/// it stays a plain literal.
const default_max_frame_bytes: usize = 1_048_576;

pub const SessionLimits = struct {
    /// Max pipelined calls queued against a single pending answer.
    queue_cap: usize = 1024,
    /// Max owned bytes held by pipelined calls queued against pending answers
    /// and by the field and tag names of projections waiting on them, summed
    /// across the session. `queue_cap` bounds a count, and each queued call is
    /// a frame-sized owned copy, so the count alone leaves a partner
    /// `queue_cap * max_frame_bytes` per answer it never resolves. A
    /// projection's name can be as long as a frame too.
    max_queued_call_bytes: u32 = 1 << 24,
    /// Max live or detached inbound answer obligations held at once.
    max_inbound_answers: usize = 65_536,
    /// Max listeners or stored-answer projections anchored on one target.
    max_listeners_per_target: usize = 64,
    /// Max exact-incarnation hops through stored promise resolutions before a
    /// dependent call, projection, or listener receives a terminal break.
    /// Also bounds shortening validation and rewriting. A rewrite may stop
    /// at an intermediate promise without changing the call's authority.
    /// A Host promise chain longer than this reads as broken.
    max_resolution_chain: usize = 64,
    /// Max local deliveries surfaced from one resolution drain (engine-enforced).
    max_local_deliveries: usize = 4096,
    /// Max partner-introduced imports. Locally allocated exports are bounded by
    /// our own sends, so exports do not share this cap.
    max_imports: usize = 1_048_576,
    /// Max deposited gifts waiting in this session's gift registry.
    max_deposited_gifts: u32 = 65_536,
    /// Max requested bytes retained by deposited gifts. Kept as `u32` beside
    /// the other bounded retained counts so the resource knobs fill whole
    /// session words without growing every Peer.
    max_deposited_gift_bytes: u32 = 1 << 24,
    /// Max owned resolution bytes retained across sent inbound answers. This
    /// durable table budget is separate from transient outbound flow control.
    max_retained_sent_answer_bytes: u32 = 1 << 24,
    /// Max early withdraws parked while waiting for deposits on another session.
    max_pending_withdraws: u32 = 4_096,
    /// Max pending answers of this session the Host holds as lifted capability
    /// promises at once (ADR-0068). Each holds a payload retain and a row until
    /// the answer settles, so the partner's open questions bound them, and this
    /// bounds them again when the partner passes many at once.
    max_lifted_answers: u32 = 4_096,
    /// Max bytes the Host holds for this session's settled answers: its own
    /// copies of their data and the promises lifted from them (ADR-0068). A
    /// value can name one settled answer many times, and each mention is a
    /// promise that owns a copy, so a frame's size does not bound them. The
    /// Host charges each through `Session.chargeHostData` before it makes it:
    /// a copy at what the session charged to retain the resolution, and a
    /// promise at a fixed size whatever its answer settled to. A lift past the
    /// bound fails its one call, and a pending lift that settles past it
    /// breaks.
    max_lifted_answer_bytes: u32 = 1 << 24,
    /// Max resolved sturdyref enlivenments cached for dedup. Overflow evicts
    /// oldest because a miss costs one bootstrap fetch, not correctness. A
    /// `u32`, because the cache links its rows by `u32` index.
    max_sturdyref_cache_entries: u32 = 256,
    /// Max element visits one message's set and struct uniqueness checks may
    /// spend: comparing equal-hashed elements, and hashing a nested set's
    /// elements again for each set around it. An element inside N nested sets
    /// costs N - 1 visits, plus one for each 64 bytes it holds, and a message
    /// that needs more is refused.
    max_compare_visits: usize = 1 << 16,
    /// Max inbound frame bytes. Peer enforces this before whole-frame copying
    /// or queueing, packet admission, and stream materialization.
    max_frame_bytes: usize = default_max_frame_bytes,
};
