//! Host pump scheduling and embedder action admission.
//!
//! Schedule visits, resume work, and flush held releases. Session notices
//! have their own reserved capacity in notifications.zig.

const engine = @import("engine");
const notices = @import("../notifications.zig");
const host_mod = @import("../../host.zig");
const host_action = @import("../action.zig");

const Host = host_mod.Host;
const HostSession = host_mod.HostSession;
const HostAction = host_action.HostAction;

/// Note that `peer_handle` has enqueued-but-unencoded outbound. The top-level
/// verb's unwind drives it. Deduplicated, and legal under the latch. This is
/// how a nested verb's outbound reaches the wire.
///
/// `Node.visits` is the encode worklist (sessions that need
/// `Served.driveFed`). `HostAction.flush` is a different queue: the embedder
/// signal that outbound frames are ready to write.
pub fn markDirty(self: *Host, peer_handle: engine.PeerHandle) void {
    scheduleSessionWork(self, peer_handle, true);
}

/// Stage teardown work without manufacturing an embedder flush wake. Session
/// cancellation requested inside a callback is consumed by that verb's unwind.
/// Outside a callback, the embedding's next progress step drives `finishVerb`.
pub fn scheduleDeferredSessionWork(self: *Host, peer_handle: engine.PeerHandle) void {
    scheduleSessionWork(self, peer_handle, false);
}

/// A complete stream frame is retained behind local pressure. Reuse the
/// session's already-reserved FLUSH wake. The feed that holds the input
/// queues it, and so does the taken frame that makes room
/// (`HostSession.takeOutbound`). A byte-fed action drain resumes the input as
/// it hands that FLUSH out (`HostSession.resumeAtDrain`).
pub fn scheduleFeedResume(self: *Host, session: *HostSession) void {
    session.flow.feed_resume_pending = true;
    notices.post(self, .flush, session.peer_handle);
}

fn scheduleSessionWork(self: *Host, peer_handle: engine.PeerHandle, wake_embedder: bool) void {
    const session = self.sessions.get(peer_handle) orelse return;
    if (session.control.flush_pending or session.isTerminating()) return;
    // Registration reserved the seat, so scheduling after protocol authority
    // moves is infallible.
    session.served.port.peer.requestVisit();
    session.control.flush_pending = true;
    // Dirty work is also a wake for a byte-fed embedder. This matters when a
    // finite host quantum expires immediately after a node action or handoff
    // marks a session: no outbound frame may exist yet, but another Host verb
    // must still be prompted to resume the dirty FIFO.
    if (wake_embedder and !session.control.close_action_pending)
        notices.post(self, .flush, peer_handle);
}

/// Wake the embedder when a finite scheduler slice ended on work that belongs
/// to the Host rather than to one session. A resume action is separate from
/// `.flush`: there may be no session and no bytes to write, but stopping at
/// `nextAction == null` would strand the Node's remaining work.
pub fn queueResumeAction(self: *Host) !void {
    if (self.resume_action_pending) return;
    try self.reserveActions(1);
    self.actions.pushReserved(.resume_work);
    self.resume_action_pending = true;
}

pub const WorkLane = enum(u2) {
    session,
    node,
    handoff,
    local,

    pub fn next(self: WorkLane) WorkLane {
        return switch (self) {
            .session => .node,
            .node => .handoff,
            .handoff => .local,
            .local => .session,
        };
    }
};

pub fn hasInternalWork(self: *const Host) bool {
    return self.vat.local_ingress.pending_turns != 0 or hasSessionWork(self) or
        self.node.hasAction() or
        self.node.nextHandoffChange() != null;
}

/// Whether the session lane has a session to visit.
pub fn hasSessionWork(self: *const Host) bool {
    return self.node.hasVisit();
}

/// The next session to visit. One the Host marked is always visited. One only
/// its Peer asked for (`Peer.requestVisit`) is passed over when its
/// frames are already encoded, which need only the embedder's FLUSH, or when
/// its own drive has sent them since.
pub fn takeDirty(self: *Host) ?*HostSession {
    while (self.node.takeVisit()) |peer_handle| {
        const session = self.sessions.get(peer_handle) orelse continue;
        const marked = session.control.flush_pending;
        session.control.flush_pending = false;
        if (marked or session.sessionClosed() or session.served.port.peer.holdsUnencoded()) return session;
        if (session.served.hasOutbound()) notices.post(self, .flush, peer_handle);
    }
    return null;
}

/// Note that `session`'s peer holds answer releases at its queue tail
/// (`engine.Peer.holdsAnswerReleases`). Not encode work: the session's next
/// message carries them, or `flushHeldReleases` sends them at the park.
pub fn holdReleases(self: *Host, session: *HostSession) void {
    if (session.flow.releases_held) return;
    self.held_releases.push(&self.sessions, session.peer_handle);
    session.flow.releases_held = true;
}

/// Encode every held answer release and queue its flush: the embedder is
/// about to park, so no message of its own will carry them. Returns whether
/// any session gained outbound bytes. A refused encode (memory or outbound
/// pressure) keeps that session held and the rest of the list intact.
pub fn flushHeldReleases(self: *Host) !bool {
    try self.refuseReentry();
    var flushed = false;
    // Retry a pressured row at the tail, at most once per park.
    const count = self.held_releases.count();
    for (0..count) |_| {
        const entry = self.held_releases.take(&self.sessions) orelse break;
        const session = entry.value.*;
        const peer_handle = entry.handle;
        session.flow.releases_held = false;
        if (session.isTerminating()) continue;
        // Each frame commits separately. Even when the next frame runs
        // out of memory, the writer can drain the committed prefix.
        defer if (session.served.hasOutbound()) {
            notices.post(self, .flush, peer_handle);
            flushed = true;
        };
        // tolerant: a refusal for pressure keeps the row, and any other one is
        // the Peer's own failure, which its next visit retires.
        _ = session.served.port.peer.flushAnswerReleases() catch |err| {
            switch (err) {
                error.OutOfMemory => {
                    holdReleases(self, session);
                    return error.OutOfMemory;
                },
                error.OutboundBackpressure => holdReleases(self, session),
                // The peer projected this deferred failure and owns its abort.
                else => markDirty(self, peer_handle),
            }
        };
    }
    return flushed;
}

pub fn queueHostAction(self: *Host, action: HostAction) !void {
    // The ceiling of already-promised notifications lives on the Host; this
    // append is the one slot beyond it.
    try self.reserveActions(1);
    self.actions.pushReserved(action);
}
