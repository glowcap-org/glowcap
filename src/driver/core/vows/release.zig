//! Explicit Host-vow release and session-teardown retirement.

const std = @import("std");
const Broken = @import("foundation").break_cause.Broken;

const actors = @import("actors");

const host_mod = @import("../host.zig");
const host_pump = @import("../host/pump.zig");
const settlement = @import("settlement.zig");
const capability_promise = @import("../capability_promise.zig");

const Host = host_mod.Host;
const HostSession = host_mod.HostSession;
const VowRow = settlement.VowRow;
const PendingCancel = settlement.PendingCancel;

fn cancelPending(self: *Host, row: *VowRow, session: *HostSession) PendingCancel.CancelError!void {
    return cancelPendingWith(self, row, session, .fallible);
}

fn cancelPendingTerminal(self: *Host, row: *VowRow, session: *HostSession) void {
    cancelPendingWith(self, row, session, .terminal);
}

/// Whether a cancel may refuse. A terminal cancel runs where no refusal has
/// a receiver (teardown, a failed admission's unwind), so the fallible half
/// takes its terminal callback there.
pub const CancelMode = enum { fallible, terminal };

fn CancelResult(comptime mode: CancelMode) type {
    return switch (mode) {
        .fallible => PendingCancel.CancelError!void,
        .terminal => void,
    };
}

fn cancelPendingWith(self: *Host, row: *VowRow, session: *HostSession, comptime mode: CancelMode) CancelResult(mode) {
    switch (mode) {
        .fallible => try detachPending(self, row, session, mode),
        .terminal => detachPending(self, row, session, mode),
    }
    self.finishSessionOperation(session);
    settlement.markRowSettled(self, row);
}

/// Stop a pending row hearing its answer: take back its listener, or run the
/// cancel its delivery installed. `home` is the session whose Port holds a
/// session row's listener, or null for a row no session owns. A refusal
/// leaves the row as it was.
pub fn detachPending(self: *Host, row: *VowRow, home: ?*HostSession, comptime mode: CancelMode) CancelResult(mode) {
    std.debug.assert(!row.settled);
    switch (row.pending_cancel) {
        .unpublished => unreachable,
        .row_listener => |installed| {
            const listener = (if (home) |session|
                session.served.port.takeListener(&self.vat, row.vow)
            else
                self.vat.takeListener(row.vow)) orelse unreachable;
            std.debug.assert(listener.func == installed.func and listener.ctx == installed.ctx);
        },
        .infallible, .shared_answer => |owned| owned.func(self, row.id, owned.owner),
        .fallible_no_answer => |owned| switch (mode) {
            .fallible => {
                std.debug.assert(row.answer_release == .none);
                try owned.func(self, row.id, owned.owner);
            },
            .terminal => owned.terminal_func(self, row.id, owned.owner),
        },
    }
}

/// Retire an exact owned observer using its admission-reserved answer release.
/// No callback survives this boundary and cancellation requires no allocation.
/// The caller must possess the installed observer, not merely a public vow ID.
pub fn cancelObserved(self: *Host, vow_id: u64, observer: *anyopaque) void {
    self.assertOwner();
    const row = self.vows.get(vow_id) orelse unreachable;
    std.debug.assert(!row.settled and row.inner.context() == observer);
    if (row.watcher != null) {
        // A watching promise still needs the fire. The observer's release
        // reservation carries over to the row's own release there.
        row.inner = .none;
        row.handle_released = true;
        return;
    }
    const session = self.sessions.get(row.peer().?) orelse unreachable;
    retireUnwatched(self, row, session);
}

/// Retire an unsettled row nothing holds any more, neither a handle, an
/// observer, nor a watching promise: cancel its producer, settle the answer
/// it observed, and free it.
pub fn retireUnwatched(self: *Host, row: *VowRow, session: *HostSession) void {
    cancelPendingTerminal(self, row, session);
    settlement.settleObservedAnswer(self, row, session);
    settlement.retireRow(self, row);
}

/// Release one public Host vow. A peer-visible answer emits `op:gc-answers`. A
/// local listen answer retires directly in Session. A local actor vow owns no
/// answer. Every fallible no-answer cancellation completes before another
/// effect, and peer-visible release is queued before infallible producer teardown,
/// so an error always leaves one retryable public handle.
///
/// Cancelling a producer can publish wire GC for its retained arguments. A pump
/// at that point could run the producer's own settlement, such as a promise
/// break parked behind outbound pressure, while this release still holds the
/// row and the operation. The callback latch holds until the row is retired,
/// and the committed work drains once afterward, including after a refusal.
pub fn release(self: *Host, vow_id: u64) !void {
    try self.refuseReentry();
    const row = self.vows.get(vow_id) orelse {
        @import("../enliven.zig").releaseParkedVow(self, vow_id);
        return;
    };
    // A handle released while a promise watched the row is gone to the
    // application, so a second release finds nothing, as with a retired row.
    if (row.handle_released) return;
    if (row.inner != .none) return error.AlreadyListening;
    // A row settled by its fire has a completion queued for the drain, or
    // drained already. A row this release cancels has neither.
    const fired = row.settled;
    if (row.role == .owning) {
        if (row.role.owning.destination != .public) return error.SessionlessVow;
        // A watching promise still wants the answer, so the row stays for
        // its reply's publish with the handle gone (ADR-0068).
        if (row.watcher != null) {
            row.handle_released = true;
            return;
        }
        return @import("../host/local_completion.zig").releasePending(self, row);
    }
    const peer_handle = row.peer() orelse {
        std.debug.assert(row.settled);
        retireReleased(self, row, fired);
        return;
    };
    const session = self.sessions.get(peer_handle) orelse {
        std.debug.assert(row.settled);
        retireReleased(self, row, fired);
        return;
    };
    const hold = self.callback_latch.hold();
    defer {
        hold.release();
        host_pump.finishCommittedWork(self, session);
    }
    const wire_dead = !session.wireLive();
    // A watching promise settles from the fire, so the row outlives its
    // handle and releases itself there (ADR-0068). A dead wire has no fire
    // to wait for, and the session's close breaks the promise.
    if (row.watcher != null and !row.settled and !wire_dead) {
        try self.checkSession(session);
        if (settlement.ownsWireAnswer(row, session))
            row.observer_release = try session.served.port.peer.reserveAnswerRelease();
        row.handle_released = true;
        return;
    }
    if (row.answer_release == .shared) {
        const owned = row.pending_cancel.shared_answer;
        if (!row.settled) {
            cancelPendingTerminal(self, row, session);
        } else {
            owned.func(self, row.id, owned.owner);
        }
        retireReleased(self, row, fired);
        return;
    }
    if (wire_dead) {
        if (!row.settled) cancelPendingTerminal(self, row, session);
        settlement.cancelObserverRelease(row, session);
        settlement.retireAnswerInSession(row, session);
        retireReleased(self, row, fired);
        return;
    }
    try self.checkSession(session);

    if (!row.settled and row.pending_cancel == .fallible_no_answer)
        try cancelPending(self, row, session);

    const wire_answer = settlement.ownsWireAnswer(row, session);
    if (wire_answer) {
        const answer = switch (row.vow) {
            .far => |answer| answer,
            .local => unreachable,
        };
        const peer = session.served.port.peer;
        const reservation = try peer.reserveAnswerRelease();
        peer.publishAnswerRelease(reservation, answer);
        host_pump.markDirty(self, session.peer_handle);
    }

    if (!row.settled) try cancelPending(self, row, session);
    if (row.answer_release == .owned and !wire_answer) settlement.retireAnswerInSession(row, session);
    retireReleased(self, row, fired);
}

/// Retire a released row, unless it fired and a promise asked for since
/// still waits on the drain for its staging (ADR-0068): then the handle goes
/// and the row stays for the drain, which stages the promise and retires the
/// row. A row this release cancelled has no drain coming and retires here.
fn retireReleased(self: *Host, row: *VowRow, fired: bool) void {
    if (fired and row.completion == .none) if (row.watcher) |watcher| if (capability_promise.vowPromiseAwaitsStaging(self, watcher)) {
        row.handle_released = true;
        return;
    };
    settlement.retireRow(self, row);
}

/// Retire every vow edge owned by `session` before its Port is freed. Each
/// list drains from its head, and each turn retires the head, so a callback
/// that retires another row of the list leaves the drain correct. Held
/// operations go first: a resolver row owes this session a deferred answer,
/// and a wire-answer row still finds its source session at retire. Ordinary
/// rows then cancel their exact producer before destruction.
pub fn dropSessionRows(self: *Host, session: *HostSession, reason: []const u8) void {
    const peer_handle = session.peer_handle;
    while (session.vow_rows.held) |row| switch (row.role) {
        .local_resolver, .wire_resolver => |held| {
            std.debug.assert(held.peer == peer_handle);
            const entry = self.resolver_index.get(held.resolver) orelse unreachable;
            std.debug.assert(entry.vow_id == row.id);
            self.vat.breakVow(entry.vat_resolver, Broken.unnamed(reason)) catch |err| switch (err) {
                // The reason could not be copied into the settle arena. The
                // vow still breaks, under a reason that needs no allocation.
                error.OutOfMemory => self.vat.breakVowTerminal(entry.vat_resolver, "session released"),
                // The row is indexed and unsettled, and rows drop only at the
                // top level, outside any turn or callback.
                else => unreachable,
            };
            // The break reaches the deferred answer's listeners, never this row.
            std.debug.assert(session.vow_rows.held == row);
            settlement.markRowSettled(self, row);
            std.debug.assert(self.resolver_index.remove(held.resolver));
            settlement.retireRow(self, row);
            self.finishSessionOperation(session);
        },
        .wire_forward => |forward| {
            std.debug.assert(forward.source == peer_handle);
            retireWireAnswer(self, row, reason);
        },
        else => unreachable,
    };

    while (session.vow_rows.owned) |row| {
        if (row.role == .wire_forward) {
            retireWireAnswer(self, row, reason);
            continue;
        }
        settlement.cancelObserverRelease(row, session);
        // An unsettled row here was never fired, so its observer still waits.
        const waiting: settlement.Observer = if (row.settled) .none else row.inner;
        if (!row.settled) {
            cancelPendingTerminal(self, row, session);
        } else if (row.answer_release == .shared) {
            const owned = row.pending_cancel.shared_answer;
            owned.func(self, row.id, owned.owner);
        }
        // A producer's cancel ends its own state, never this row.
        std.debug.assert(session.vow_rows.owned == row);
        settlement.retireRow(self, row);
        waiting.fire(peer_handle, .{ .broken = Broken.unnamed(reason) });
    }
}

/// Either end may close first. Retire the actual producer's exact listener
/// and answer before returning the completion box, even when that producer's
/// session stays open.
fn retireWireAnswer(self: *Host, row: *VowRow, reason: []const u8) void {
    const producer = self.sessionForPeer(row.peer().?) orelse unreachable;
    const observer = row.inner;
    std.debug.assert(observer != .none);
    retireUnwatched(self, row, producer);
    observer.fire(producer.peer_handle, .{ .broken = Broken.unnamed(reason) });
}
