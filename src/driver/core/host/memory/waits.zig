//! One session's wait for the Host's memory. A session can wait for three
//! things at once, and each is marked by itself, so what ends one wait never
//! ends or hurries another. `Wait.after` is the only step a wait takes, and
//! the wait laws prove it (`test/driver/memory_wait_laws/LAWS.bend`).

const foundation = @import("foundation");
const HostSession = @import("../../host.zig").HostSession;
const limits = @import("limits.zig");
const holdings = @import("holdings.zig");

/// The Host owes a flush for each direction it holds. A single flush
/// offers both, but a successful read or write clears only its own.
pub const Room = packed struct(u8) {
    input: bool = false,
    output: bool = false,
    wait: Wait = .idle,

    /// Changing the wait alone leaves both outstanding retries in place.
    fn after(self: Room, comptime event: Wait.Event) Room {
        return .{ .input = self.input, .output = self.output, .wait = self.wait.after(event) };
    }

    pub fn held(self: Room) bool {
        return self.input or self.output;
    }

    pub fn waiting(self: Room) bool {
        return self != Room{};
    }
};

/// Each cause owns two bits. The two remaining bits of the session's
/// room byte say which directions the Host must offer again.
pub const Wait = packed struct(u6) {
    input: Mark = .none,
    read_buffer: Mark = .none,
    write_buffer: Mark = .none,

    pub const idle: Wait = .{};

    /// What a session waits for.
    pub const Cause = enum {
        /// Memory refused the session's input.
        input,
        /// The buffer its transport reads into, or keeps unread bytes in.
        read_buffer,
        /// The buffer for the wire form of its next sealed frame.
        write_buffer,
    };

    /// How long one cause has been refused, in patience boundaries.
    pub const Mark = enum(u2) {
        /// It is not refused.
        none,
        /// It was refused, and no boundary has passed since.
        since,
        /// It was still refused at a boundary. The Host may end a session for
        /// it at the next one.
        through,

        /// The mark of `cause` once `event` has happened.
        pub fn after(self: Mark, cause: Cause, event: Event) Mark {
            return switch (event) {
                .refused => |refused| if (refused == cause and self == .none) .since else self,
                .ended => |ended| if (ended == cause) .none else self,
                .frame_read => if (cause == .write_buffer) self else .none,
                .measured => if (self == .since) .through else self,
                .restarted => if (self == .since) .since else .none,
                .stopped => .none,
            };
        }
    };

    pub const Event = union(enum) {
        /// Memory refused this. A cause that already waits is not started over.
        refused: Cause,
        /// What was refused was given: the buffer was made, or the input no
        /// longer waits for memory.
        ended: Cause,
        /// One of the session's frames was read, which took its input and the
        /// buffer the input was read into. Output still waits for its own.
        frame_read,
        /// A patience boundary passed.
        measured,
        /// The Host ended a session for the waits a boundary had measured, so
        /// those start over. A wait that began since keeps its place.
        restarted,
        /// The limit stopped refusing, or the session ended.
        stopped,
    };

    pub fn mark(self: Wait, cause: Cause) Mark {
        return switch (cause) {
            .input => self.input,
            .read_buffer => self.read_buffer,
            .write_buffer => self.write_buffer,
        };
    }

    pub fn after(self: Wait, event: Event) Wait {
        return .{
            .input = self.input.after(.input, event),
            .read_buffer = self.read_buffer.after(.read_buffer, event),
            .write_buffer = self.write_buffer.after(.write_buffer, event),
        };
    }

    pub fn isIdle(self: Wait) bool {
        return self == idle;
    }

    pub fn inputDue(self: Wait) bool {
        return self.input == .through or self.read_buffer == .through;
    }

    pub fn isDue(self: Wait) bool {
        return self.inputDue() or self.write_buffer == .through;
    }
};

/// Pass on the result of a feed or resume its embedder made for `session`,
/// noting one that was refused for memory.
pub fn noting(session: *HostSession, result: anytype) @TypeOf(result) {
    return result catch |err| {
        if (err == error.OutOfMemory) markRefused(session, .input);
        return err;
    };
}

/// Mark a refusal only under a live limit. Queued output waits for
/// the Host to offer it again, even when it belongs to a closing session.
pub inline fn markRefused(session: *HostSession, cause: Wait.Cause) void {
    // Repeated input offers cannot restart a wait. A write must still
    // enroll another flush after each failed attempt to seal its frame.
    if (cause != .write_buffer and session.room.wait.mark(cause) != .none) return;
    if (limits.refusing(session.host) == null) {
        if (cause == .write_buffer) discardSample(session);
        return;
    }
    if (cause == .write_buffer) {
        // A failed seal tells us nothing about the transport's progress.
        // The retry now owns the observation.
        session.undrained_bytes = 0;
        hold(session);
        session.room.output = true;
    }
    if (!session.canServeInput()) return;
    if (!session.room.held()) observe(session);
    session.room.wait = session.room.wait.after(.{ .refused = cause });
    const state = &session.host.memory_state;
    if (state.wait == .idle) state.wait = .pending;
}

fn observe(session: *HostSession) void {
    var observed = session.host.memory_state.observed();
    observed.set(foundation.handle_table.index(session.peer_handle));
}

/// A read during a wait can leave spare storage after its own retry
/// clears. Keep the same slot under observation until the wait ends.
pub fn checkBuffers(session: *HostSession) void {
    if (session.wire.check_buffers) return;
    session.wire.check_buffers = true;
    observe(session);
}

pub fn forgetSession(session: *HostSession) void {
    const memory = session.host.memory orelse return;
    // The waiter cannot repeat its allocation. Clear that demand before
    // retiring its marks and before the release pump can record a new one.
    if (!session.room.wait.isIdle()) memory.forgetUnmet();
    if (session.room.held()) dropRetry(session);
    finishSample(session, .{});
}

fn hold(session: *HostSession) void {
    if (session.room.held()) return;
    observe(session);
    const state = &session.host.memory_state;
    var retries = state.retries();
    retries.set(foundation.handle_table.index(session.peer_handle));
    state.held += 1;
}

/// Remove an enrolled retry from the Host's clock.
fn dropRetry(session: *HostSession) void {
    const state = &session.host.memory_state;
    var retries = state.retries();
    retries.unset(foundation.handle_table.index(session.peer_handle));
    state.held -= 1;
    if (state.held == 0) state.offer = .untimed;
}

/// A timer, sampled output or a spare buffer can need the observation
/// after a flush. Forget it when the last reason goes away.
fn retire(session: *HostSession, remaining: Room) void {
    session.room = remaining;
    if (!remaining.waiting() and session.undrained_bytes == 0 and !session.wire.check_buffers) {
        var observed = session.host.memory_state.observed();
        observed.unset(foundation.handle_table.index(session.peer_handle));
    }
}

/// One flush offers both directions. Only making the buffer or reading
/// the frame settles the corresponding wait.
pub fn offered(session: *HostSession) void {
    dropRetry(session);
    retire(session, .{ .wait = session.room.wait });
}

/// Satisfying one cause leaves the others in place.
fn completed(session: *HostSession, remaining: Room) void {
    if (session.room == remaining) return;
    if (session.room.held() and !remaining.held()) dropRetry(session);
    retire(session, remaining);
}

pub fn cancelInputRetry(session: *HostSession) void {
    completed(session, .{ .output = session.room.output, .wait = session.room.wait });
}

pub fn frameRead(session: *HostSession) void {
    completed(session, .{ .output = session.room.output, .wait = session.room.wait.after(.frame_read) });
}

pub fn bufferMade(session: *HostSession, buffer: Wait.Cause) void {
    const room = session.room;
    completed(session, .{
        .input = room.input and buffer != .input,
        .output = room.output and buffer != .write_buffer,
        .wait = room.wait.after(.{ .ended = buffer }),
    });
}

/// `session` holds input the limit refused, with no
/// caller to offer it again. The Host hands the session its flush once
/// there is room (`wakeHeld`), and the refusal starts a wait as a refused
/// feed does.
pub fn holdForRoom(session: *HostSession) void {
    hold(session);
    session.room.input = true;
    markRefused(session, .input);
}

pub fn stopWait(session: *HostSession) void {
    finishSample(session, session.room.after(.stopped));
}

/// Finish the expired causes and keep any that began during this
/// interval. The caller needs both facts when they overlap.
pub fn restart(session: *HostSession) bool {
    const wait = session.room.wait;
    if (wait.isIdle() or !session.canServeInput()) {
        stopWait(session);
        return false;
    }
    // Restart only clears expired marks. A change means at least one
    // expired, even if a later refusal is still waiting.
    const remaining = session.room.after(.restarted);
    finishSample(session, remaining);
    return wait != remaining.wait;
}

fn finishSample(session: *HostSession, remaining: Room) void {
    session.wire.check_buffers = false;
    session.undrained_bytes = 0;
    retire(session, remaining);
}

/// Only the prefix present at the start of the wait counts. The queue
/// can stay full as that prefix drains and new frames take its place.
pub inline fn outputTaken(session: *HostSession, bytes: usize) void {
    if (session.undrained_bytes == 0) return;
    session.undrained_bytes -|= bytes;
    if (session.undrained_bytes == 0) retire(session, session.room);
}

pub fn discardSample(session: *HostSession) void {
    outputTaken(session, session.undrained_bytes);
}

pub inline fn sampleOutput(session: *HostSession) void {
    const bytes = holdings.queuedOutput(session);
    if (bytes == session.undrained_bytes) return;
    if (bytes == 0) return discardSample(session);
    if (session.undrained_bytes == 0) observe(session);
    session.undrained_bytes = bytes;
}

pub fn measureWait(session: *HostSession, sample: bool) void {
    session.room.wait = session.room.wait.after(.measured);
    if (sample) sampleOutput(session);
}
