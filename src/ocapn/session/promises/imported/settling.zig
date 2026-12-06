//! Settling subscriptions for imported promises.
//!
//! A promise incarnation may have one next-profile wire listener that fans out
//! to local application answers and an optional Node consumer. The subscription
//! owns claim, unlink, shortening moves, and rollback.

const std = @import("std");
const model = @import("model");
const session = @import("../../mod.zig");
const listen_claims = @import("../../listen_claims.zig");

const Session = session.Session;
const Error = session.Error;
const ImportedPromise = session.ImportedPromise;
const ImportRelease = session.ImportRelease;

/// Prepared local-consumer move for a shortening callback. A target with no
/// subscription takes the source's row directly. A subscribed target keeps
/// its wire listener and receives this preallocated merged follower list.
pub const SettlingMovePlan = struct {
    source: session.PromiseIncarnation,
    target: model.ImportPosition,
    converges: bool,
    primary: ?model.AnswerPosition = null,
    followers: std.ArrayList(session.OutboundAnswerTarget) = .empty,
    /// The hold the target takes when the source's consumers are its first.
    target_hold: ?*ImportRelease = null,

    pub fn deinit(self: *SettlingMovePlan, allocator: std.mem.Allocator) void {
        self.followers.deinit(allocator);
        if (self.target_hold) |hold| hold.destroyListener(allocator);
        self.* = undefined;
    }
};

/// The first consumer attached to `entry`'s listener: take `hold`, which
/// keeps the promise's import row while a consumer waits on it. Every hold
/// is taken here, from one its fallible attach site prepared.
fn takeHold(self: *Session, entry: *ImportedPromise, hold: *ImportRelease) void {
    std.debug.assert(entry.settling_hold == null);
    hold.take(self);
    entry.settling_hold = hold;
}

/// The last consumer left `entry`'s listener, or its callback was consumed:
/// give the hold back. A release made meanwhile stayed off the wire, and the
/// import release outbox now carries it, which retires the row once it
/// records. Every hold is given back here.
pub fn giveBackHold(self: *Session, entry: *ImportedPromise) void {
    const hold = entry.settling_hold orelse unreachable;
    entry.settling_hold = null;
    hold.settle(self);
    if (hold.live == 0) hold.destroy(self) else hold.ready();
}

/// Arm this promise incarnation's one next-profile wire settling
/// subscription for one local application or Node consumer, which takes the
/// hold (`takeHold`). False means the target already has an armed listener
/// or no row. Convergence joins consumers through `prepareSettlingMove`
/// instead of sending another listener.
pub fn claimSettlingListener(
    self: *Session,
    import_position: model.ImportPosition,
    listener_export: model.ExportPosition,
    answer: ?model.AnswerPosition,
) !bool {
    const entry = findImportedPromise(self, import_position) orelse return false;
    if (entry.listenerArmed() or !self.imports.contains(import_position)) return false;
    if (answer) |application_answer| {
        if (self.outbound_answers.getPtr(application_answer) == null) return false;
        const purpose = self.exports.purpose(listener_export) orelse return false;
        switch (purpose) {
            .application_answer => |linked| if (linked != application_answer) return false,
            .none, .projected_actor, .forwarding, .local_promise_answer, .node_settling, .retired, .shortening_pending, .shortening_complete => return false,
        }
    }
    takeHold(self, entry, try ImportRelease.prepareForListener(self, import_position));
    if (answer) |application_answer| setAnswerSettlingLink(self, application_answer, import_position, 0);
    entry.settling_listener_export = listener_export;
    entry.settling_answer = answer;
    entry.settling_node_claimed = answer == null;
    followConsumers(self, entry, import_position);
    return true;
}

/// Write an armed listener's purpose from its entry's consumers. Every
/// change to the consumers that leaves the listener armed ends here.
/// An application answer takes the callback, and a Node beside it hears the
/// same callback through the Host's interception of that answer. A Node alone
/// takes `.node_settling`. With no consumer the hold is given back, and the
/// listener is a pending retired resolver that consumes one callback in
/// flight. It leaves at once when the partner holds no mention, which
/// disarms the entry.
fn followConsumers(self: *Session, entry: *ImportedPromise, position: model.ImportPosition) void {
    std.debug.assert(entry.listenerArmed());
    std.debug.assert(entry.settling_hold != null or !entry.listenerConsumed());
    if (!entry.listenerConsumed() and entry.settling_hold != null) giveBackHold(self, entry);
    const listener = entry.settling_listener_export;
    const source: session.PromiseIncarnation = .{ .position = position, .row_id = entry.row_id };
    const purpose: session.ResolverPurpose = if (entry.settling_answer) |answer|
        .{ .application_answer = answer }
    else if (entry.settling_node_claimed)
        .{ .node_settling = .{ .settling_source = source } }
    else
        .{ .retired = .{ .settling_source = source, .state = .pending } };
    if (self.exports.purpose(listener) == null) {
        // A Node claim names the fresh bare listener the Node allocated.
        std.debug.assert(purpose == .node_settling);
        self.exports.setPurpose(listener, purpose);
    } else self.replaceResolverPurpose(listener, purpose);
    if (purpose == .retired) self.releaseRetiredResolverIfUnmentioned(listener);
}

/// Whether `import_position`'s listener is armed with no consumer: the
/// partner still holds it, and a new consumer adopts it.
pub fn settlingListenerUnconsumed(self: *Session, import_position: model.ImportPosition) bool {
    const entry = findImportedPromise(self, import_position) orelse return false;
    return unconsumed(entry);
}

fn unconsumed(entry: *const ImportedPromise) bool {
    return entry.listenerArmed() and !entry.listenerConsumed();
}

/// Whether an unconsumed listener's one callback has reached this side.
pub const ListenerCallback = enum {
    /// The partner sent it, so the resolver becomes a `.complete` tombstone.
    arrived,
    /// The partner may still send it, so the resolver stays `.pending` and
    /// consumes it without reading the entry or its row.
    owed,
};

/// Cut an armed listener nobody consumes from its entry, which holds nothing
/// for it, and retire the resolver with no source, so its callback reads no
/// entry or row. A shortening callback (`arrived`) and the row's retirement
/// (`owed`) end it here.
fn endUnconsumedListener(self: *Session, entry: *ImportedPromise, callback: ListenerCallback) void {
    std.debug.assert(unconsumed(entry));
    std.debug.assert(entry.settling_hold == null);
    std.debug.assert(entry.settling_followers.items.len == 0);
    const resolver = entry.settling_listener_export;
    // Presence and purpose are certain because `claimSettlingListener` set
    // `settling_listener_export` beside the purpose it wrote, and
    // `followConsumers` writes `.retired` for an armed entry with no consumer.
    const purpose = self.exports.purpose(resolver) orelse unreachable;
    switch (purpose) {
        .retired => {},
        else => unreachable,
    }
    entry.settling_listener_export = .from(0);
    const state: session.RetiredResolverState = switch (callback) {
        .arrived => .complete,
        .owed => .pending,
    };
    self.replaceResolverPurpose(resolver, .{ .retired = .{ .state = state } });
    self.releaseRetiredResolverIfUnmentioned(resolver);
}

/// The row of `entry` retires: cut a listener still armed, which has no
/// consumer, since a consumer's hold keeps the row.
pub fn cutRetiringListener(self: *Session, entry: *ImportedPromise) void {
    std.debug.assert(entry.settling_hold == null);
    if (entry.listenerArmed()) endUnconsumedListener(self, entry, .owed);
}

/// Give `import_position`'s unconsumed listener to one new consumer, the
/// Node when `answer` is null, and return it. The partner already holds that
/// listener, so nothing reaches the wire. `answer` is a fresh listen record
/// no export serves yet. The consumer's hold is the one fallible step, taken
/// before anything changes.
pub fn adoptSettlingListener(
    self: *Session,
    import_position: model.ImportPosition,
    answer: ?model.AnswerPosition,
) !model.ExportPosition {
    std.debug.assert(settlingListenerUnconsumed(self, import_position));
    const entry = findImportedPromise(self, import_position) orelse unreachable;
    std.debug.assert(entry.settling_followers.items.len == 0);
    takeHold(self, entry, try ImportRelease.prepareForListener(self, import_position));
    if (answer) |application_answer| setAnswerSettlingLink(self, application_answer, import_position, 0);
    entry.settling_answer = answer;
    entry.settling_node_claimed = answer == null;
    const listener = entry.settling_listener_export;
    followConsumers(self, entry, import_position);
    return listener;
}

/// The released answer whose row has just left was `source`'s last consumer
/// (`unlinkSettlingAnswer`), so its listener follows an entry with none.
pub fn followSettlingConsumers(self: *Session, source: session.PromiseIncarnation) void {
    // `unlinkSettlingAnswer` returned this incarnation in the same release,
    // and nothing between them touches the entry.
    const entry = findImportedPromise(self, source.position) orelse unreachable;
    std.debug.assert(entry.row_id == source.row_id);
    followConsumers(self, entry, source.position);
}

pub fn abandonSettlingListener(self: *Session, import_position: model.ImportPosition) void {
    const entry = findImportedPromise(self, import_position) orelse return;
    if (entry.settling_answer) |answer| clearAnswerSettlingLink(self, answer);
    for (entry.settling_followers.items) |follower| clearAnswerSettlingLink(self, follower.position);
    entry.settling_followers.clearRetainingCapacity();
    if (entry.settling_node_claimed and entry.settling_answer == null)
        std.debug.assert(self.exports.clearPurpose(entry.settling_listener_export) != null);
    giveBackHold(self, entry);
    entry.settling_listener_export = .from(0);
    entry.settling_answer = null;
    entry.settling_node_claimed = false;
}

pub fn settlingAnswer(self: *Session, source: session.PromiseIncarnation) ?model.AnswerPosition {
    const entry = findImportedPromise(self, source.position) orelse return null;
    if (entry.row_id != source.row_id) return null;
    return entry.settling_answer;
}

pub fn settlingListenerExport(self: *Session, source: session.PromiseIncarnation) ?model.ExportPosition {
    const entry = findImportedPromise(self, source.position) orelse return null;
    if (entry.row_id != source.row_id or !entry.listenerArmed()) return null;
    return entry.settling_listener_export;
}

pub fn settlingNodeClaimed(self: *Session, source: session.PromiseIncarnation) bool {
    const entry = findImportedPromise(self, source.position) orelse return false;
    return entry.row_id == source.row_id and entry.settling_node_claimed;
}

pub fn settlingConsumerClaimed(self: *Session, source: session.PromiseIncarnation) bool {
    const entry = findImportedPromise(self, source.position) orelse return false;
    return entry.row_id == source.row_id and entry.listenerConsumed();
}

/// Promise shortening discards the old peer's settling-only listener. When its
/// local consumers are already gone, conclude the pending race tombstone
/// instead of rearming it on the shortened target.
pub fn discardUnconsumedSettlingListener(self: *Session, source: session.PromiseIncarnation) void {
    const entry = findImportedPromise(self, source.position) orelse return;
    if (entry.row_id != source.row_id or !unconsumed(entry)) return;
    endUnconsumedListener(self, entry, .arrived);
    listen_claims.concludeSettling(&entry.sent_listen_modes);
}

/// Drop the Node consumer of `source`'s listener `resolver_export`. False
/// when that listener is not `source`'s Node-claimed one.
pub fn detachSettlingNodeConsumer(
    self: *Session,
    source: session.PromiseIncarnation,
    resolver_export: model.ExportPosition,
) bool {
    const entry = findImportedPromise(self, source.position) orelse return false;
    if (entry.row_id != source.row_id or
        !entry.listenerArmed() or
        entry.settling_listener_export != resolver_export or
        !entry.settling_node_claimed)
        return false;
    entry.settling_node_claimed = false;
    followConsumers(self, entry, source.position);
    return true;
}

/// Borrow the additional application answers sharing `primary`'s settling
/// callback. Empty when `primary` is not the subscription's inline leader.
pub fn settlingFollowersForAnswer(self: *Session, primary: model.AnswerPosition) []const session.OutboundAnswerTarget {
    const answer_entry = self.outbound_answers.getPtr(primary) orelse return &.{};
    if (!answer_entry.has_settling_target or answer_entry.settling_index != 0) return &.{};
    const promise = findImportedPromise(self, answer_entry.settling_target) orelse return &.{};
    if (promise.settling_answer != primary) return &.{};
    return promise.settling_followers.items;
}

/// Validate that every local alias is still an unsettled outbound answer. The
/// primary callback performs the wire-value validation once. Aliases share
/// that value and need only their own answer-state check.
pub fn validateSettlingFollowers(self: *Session, primary: model.AnswerPosition) !void {
    for (settlingFollowersForAnswer(self, primary)) |follower| {
        const cell = self.outbound_answers.live(follower) orelse return error.InvalidReference;
        if (cell.status() != .pending) return error.UnexpectedMessage;
    }
}

/// Apply the primary callback's outcome to every local alias without
/// re-installing its introduced imports. The one wire resolution introduced
/// those references once. Local fan-out does not create more wire mentions.
pub fn applySettlingFollowers(
    self: *Session,
    primary: model.AnswerPosition,
    resolution: model.view.Resolution,
) void {
    for (settlingFollowersForAnswer(self, primary)) |follower| {
        const cell = self.outbound_answers.live(follower) orelse unreachable;
        cell.settle(resolution);
    }
}

/// Conclude `primary`'s one-shot wire subscription and transfer its follower
/// list to the caller. The caller owns the returned list and must deinit it.
pub fn takeSettlingFollowers(
    self: *Session,
    primary: model.AnswerPosition,
) std.ArrayList(session.OutboundAnswerTarget) {
    const answer_entry = self.outbound_answers.getPtr(primary) orelse return .empty;
    if (!answer_entry.has_settling_target or answer_entry.settling_index != 0) return .empty;
    const promise = findImportedPromise(self, answer_entry.settling_target) orelse return .empty;
    if (promise.settling_answer != primary) return .empty;

    clearAnswerSettlingLink(self, primary);
    for (promise.settling_followers.items) |follower| clearAnswerSettlingLink(self, follower.position);
    const followers = promise.settling_followers;
    promise.settling_followers = .empty;
    giveBackHold(self, promise);
    promise.settling_listener_export = .from(0);
    listen_claims.concludeSettling(&promise.sent_listen_modes);
    promise.settling_answer = null;
    promise.settling_node_claimed = false;
    return followers;
}

/// Detach a released local answer from its settling subscription in O(1).
/// A released follower is swap-removed. Releasing the primary promotes the
/// final follower and retargets the surviving resolver link. When only a Node
/// consumer remains, the application resolver link is removed but the wire
/// listener stays armed for the Node.
pub fn unlinkSettlingAnswer(
    self: *Session,
    answer: model.AnswerPosition,
) ?session.PromiseIncarnation {
    const answer_entry = self.outbound_answers.getPtr(answer) orelse return null;
    if (!answer_entry.has_settling_target) return null;
    const target = answer_entry.settling_target;
    const index = answer_entry.settling_index;
    const promise = findImportedPromise(self, target) orelse {
        clearAnswerSettlingLink(self, answer);
        return null;
    };
    if (!promise.listenerArmed()) {
        clearAnswerSettlingLink(self, answer);
        return null;
    }

    if (index != 0) {
        const follower_index = index - 1;
        if (follower_index >= promise.settling_followers.items.len or
            promise.settling_followers.items[follower_index].position != answer)
        {
            clearAnswerSettlingLink(self, answer);
            return null;
        }
        const removed = promise.settling_followers.swapRemove(follower_index);
        std.debug.assert(removed.position == answer);
        if (follower_index < promise.settling_followers.items.len) {
            const moved = promise.settling_followers.items[follower_index];
            setAnswerSettlingLink(self, moved.position, target, follower_index + 1);
        }
        clearAnswerSettlingLink(self, answer);
        return null;
    }

    if (promise.settling_answer != answer) {
        clearAnswerSettlingLink(self, answer);
        return null;
    }
    if (promise.settling_followers.pop()) |promoted| {
        promise.settling_answer = promoted.position;
        setAnswerSettlingLink(self, promoted.position, target, 0);
    } else promise.settling_answer = null;
    clearAnswerSettlingLink(self, answer);
    // With no consumer left, the listener keeps serving `answer` until its
    // row leaves, and `retireApplicationResolver` then follows the consumers.
    if (promise.settling_answer == null and !promise.settling_node_claimed) {
        return .{ .position = target, .row_id = promise.row_id };
    }
    followConsumers(self, promise, target);
    return null;
}

pub fn settlingListenerClaimed(self: *Session, source: session.PromiseIncarnation) bool {
    const entry = findImportedPromise(self, source.position) orelse return false;
    return entry.row_id == source.row_id and entry.listenerArmed();
}

pub fn prepareSettlingMove(
    self: *Session,
    source: session.PromiseIncarnation,
    target: model.ImportPosition,
) !SettlingMovePlan {
    const source_entry = findImportedPromise(self, source.position) orelse return error.InvalidReference;
    if (source_entry.row_id != source.row_id or !source_entry.listenerArmed())
        return error.InvalidReference;
    const target_entry = findImportedPromise(self, target) orelse return error.InvalidReference;
    var plan: SettlingMovePlan = .{
        .source = source,
        .target = target,
        .converges = target_entry.listenerArmed(),
    };
    errdefer plan.deinit(self.allocator);
    if (target_entry.settling_hold == null)
        plan.target_hold = try ImportRelease.prepareForListener(self, target);
    if (!plan.converges) return plan;

    const target_count = @as(usize, @intFromBool(target_entry.settling_answer != null)) + target_entry.settling_followers.items.len;
    const source_count = @as(usize, @intFromBool(source_entry.settling_answer != null)) + source_entry.settling_followers.items.len;
    const total = target_count + source_count;
    if (total == 0) return plan;
    plan.primary = target_entry.settling_answer orelse source_entry.settling_answer.?;
    try plan.followers.ensureTotalCapacityPrecise(self.allocator, total - 1);
    appendAnswersExceptPrimary(self, &plan.followers, target_entry, plan.primary.?);
    appendAnswersExceptPrimary(self, &plan.followers, source_entry, plan.primary.?);
    return plan;
}

pub fn commitSettlingMove(
    self: *Session,
    plan: *SettlingMovePlan,
) void {
    const source_entry = findImportedPromise(self, plan.source.position) orelse unreachable;
    std.debug.assert(source_entry.row_id == plan.source.row_id);
    const target_entry = findImportedPromise(self, plan.target) orelse unreachable;
    std.debug.assert(source_entry.listenerConsumed());
    if (plan.target_hold) |hold| takeHold(self, target_entry, hold);
    plan.target_hold = null;

    if (!plan.converges) {
        target_entry.settling_listener_export = source_entry.settling_listener_export;
        target_entry.settling_answer = source_entry.settling_answer;
        target_entry.settling_followers = source_entry.settling_followers;
        target_entry.settling_node_claimed = source_entry.settling_node_claimed;
        source_entry.settling_followers = .empty;
        relinkSettlingAnswers(self, target_entry, plan.target);
    } else {
        std.debug.assert(target_entry.listenerArmed());
        const source_listener = source_entry.settling_listener_export;
        if (source_entry.settling_answer != null) {
            self.replaceResolverPurpose(source_listener, .{ .retired = .{ .state = .complete } });
        } else if (self.exports.purpose(source_listener)) |purpose| {
            switch (purpose) {
                .node_settling, .retired => self.replaceResolverPurpose(
                    source_listener,
                    .{ .retired = .{ .state = .complete } },
                ),
                else => std.debug.assert(self.removeOutboundResolver(source_listener)),
            }
        }
        // Keep the completed tombstone only while the partner still owns the
        // wire mention. The partner may have returned it before the shortening
        // callback reached us, so conclude that ordering here as well.
        self.releaseRetiredResolverIfUnmentioned(source_listener);
        target_entry.settling_followers.deinit(self.allocator);
        source_entry.settling_followers.deinit(self.allocator);
        target_entry.settling_answer = plan.primary;
        target_entry.settling_followers = plan.followers;
        target_entry.settling_node_claimed = target_entry.settling_node_claimed or source_entry.settling_node_claimed;
        plan.followers = .empty;
        source_entry.settling_followers = .empty;
        relinkSettlingAnswers(self, target_entry, plan.target);
    }

    giveBackHold(self, source_entry);
    // Shortening discards the source's listen, and the target's own records
    // the listen that moved there.
    source_entry.settling_listener_export = .from(0);
    listen_claims.concludeSettling(&source_entry.sent_listen_modes);
    source_entry.settling_answer = null;
    source_entry.settling_node_claimed = false;
    // The target now holds the source's consumers, a retired listener
    // included, which a consumer the move brings serves again.
    followConsumers(self, target_entry, plan.target);
}

fn appendAnswersExceptPrimary(
    self: *const Session,
    out: *std.ArrayList(session.OutboundAnswerTarget),
    entry: *const ImportedPromise,
    primary: model.AnswerPosition,
) void {
    if (entry.settling_answer) |answer| {
        if (answer != primary) out.appendAssumeCapacity(self.outbound_answers.targetOf(answer) orelse unreachable);
    }
    for (entry.settling_followers.items) |follower| {
        if (follower.position != primary) out.appendAssumeCapacity(follower);
    }
}

fn relinkSettlingAnswers(self: *Session, entry: *const ImportedPromise, target: model.ImportPosition) void {
    if (entry.settling_answer) |answer| setAnswerSettlingLink(self, answer, target, 0);
    for (entry.settling_followers.items, 1..) |follower, index|
        setAnswerSettlingLink(self, follower.position, target, index);
}

fn setAnswerSettlingLink(
    self: *Session,
    answer: model.AnswerPosition,
    target: model.ImportPosition,
    index: usize,
) void {
    const cell = self.outbound_answers.getPtr(answer) orelse unreachable;
    cell.settling_target = target;
    cell.settling_index = index;
    cell.has_settling_target = true;
}

fn clearAnswerSettlingLink(self: *Session, answer: model.AnswerPosition) void {
    const cell = self.outbound_answers.getPtr(answer) orelse return;
    cell.has_settling_target = false;
    cell.settling_index = 0;
}

fn findImportedPromise(self: *Session, import_position: model.ImportPosition) ?*ImportedPromise {
    return self.imported_promises.getPtr(import_position);
}
