//! Atomic protocol admission and validate-to-apply dispatch for one Session.
//!
//! `Session` owns the authoritative tables and scratch arenas. Protocol
//! dispatch is the operation that changes them: admit the current state,
//! validate without mutation, then apply exactly once. The owned and borrowed
//! receive paths meet in it so a codec representation cannot acquire different
//! authority rules.
//!
//! Every function operates in place. This boundary adds no allocation, copy,
//! or second argument walk. The borrowed path keeps the introduced-import
//! record produced by validation and hands that same record to apply.

const std = @import("std");
const foundation = @import("foundation");
const model = @import("model");

const session = @import("mod.zig");
const answer_notifications = @import("answers/notifications.zig");
const apply = @import("apply.zig");
const gc = @import("gc.zig");
const sent_exports = @import("apply/sent_exports.zig");
const validate = @import("validate.zig");

const AnswerPayload = session.AnswerPayload;
const AnswerTarget = session.AnswerTarget;
const Error = session.Error;
const Session = session.Session;
const Inventory = session.Inventory;

/// Record one answer settlement whose payload has already been retained.
/// Consumes `resolution` on every outcome.
pub fn recordSentResolutionTarget(
    self: *Session,
    target: AnswerTarget,
    payload: *AnswerPayload,
    resolution: model.Resolution,
    inventory: Inventory,
) !void {
    var apply_owns_resolution = false;
    errdefer if (!apply_owns_resolution) model.freeResolution(self.allocator, resolution);
    // A wire answer's settlement is a send and waits for the open session. A
    // projection's settlement is local state: only a closed session refuses it.
    switch (target.name) {
        .wire => try admitOpen(self),
        .virtual => if (self.state == .closed) return error.SessionClosed,
    }
    try answer_notifications.validateSettlement(self, target, payload, resolution, inventory);
    apply_owns_resolution = true;
    try apply.applySentResolutionTarget(self, target, payload, resolution, inventory);
}

pub fn close(self: *Session) void {
    self.state = .closed;
}

/// Exhaustive session-state admission gate (ADR-0002), run at every dispatch
/// head. Kind-specific rules remain in the per-message validators.
fn admitInState(self: *const Session, message: anytype) Error!void {
    switch (self.state) {
        .closed => return error.SessionClosed,
        .negotiating => switch (message) {
            .start_session, .abort => {},
            else => return error.UnexpectedMessage,
        },
        .open => {},
    }
}

/// The receive arena is scratch space for one message. Everything validation
/// allocates in it is freed at once when the message ends, and the reset keeps
/// up to a bounded amount of memory for the next message, so steady traffic
/// allocates nothing and a large message cannot pin its peak. A message that
/// took nothing from the arena, or gave back what it took without growing the
/// arena past that bound, leaves it as the last reset did, so the reset's walk
/// over the arena's buffers is paid only after a message that grew it.
fn resetRecvScratch(self: *Session) void {
    const state = &self.recv_scratch.state;
    const untouched = state.free_list == null and if (state.used_list) |node|
        node.next == null and node.end_index == 0 and
            self.recv_scratch.queryCapacity() <= Session.steady_recv_scratch_bytes
    else
        true;
    if (untouched) return;
    // tolerant: a retained buffer the child allocator could not shrink stays
    // until the next message that allocates, bounded by what that message took.
    _ = self.recv_scratch.reset(.{ .retain_with_limit = Session.steady_recv_scratch_bytes });
}

/// Admit a semantic operation that has no wire-message tag of its own, or a
/// verb that sends nothing yet must refuse the sessions a send refuses.
pub fn admitOpen(self: *const Session) Error!void {
    switch (self.state) {
        .closed => return error.SessionClosed,
        .negotiating => return error.UnexpectedMessage,
        .open => {},
    }
}

/// Expose the state gate so the engine can run it before route-specific
/// preparation and commit.
pub fn admits(self: *const Session, body: model.view.Body) Error!void {
    try admitInState(self, body);
}

/// Record a send whose tree nobody has inventoried yet: prepared engine
/// messages, bindings, and tests. The engine's outbound path takes the
/// inventory once at admission and records through `recordSendInventoried`.
pub fn recordSend(self: *Session, message: model.Message) !void {
    var inventoried = false;
    errdefer if (message == .resolve and !inventoried)
        model.freeResolution(self.allocator, message.resolve.resolution);
    const inventory = try session.inventory.ofMessage(self, message, session.inventory.NoMeter);
    defer inventory.deinit(self.allocator);
    inventoried = true;
    return recordSendInventoried(self, message, inventory);
}

/// The checks `recordSendInventoried` makes before it commits, for a carrier
/// that encodes `message` between the two (ADR-0064). Borrows `message`.
pub fn validateSendInventoried(self: *Session, message: model.Message, inventory: Inventory) !void {
    try admitInState(self, message);
    try validate.validateSend(self, message, inventory);
}

/// Commit a send `validateSendInventoried` accepted, with no session
/// mutation between the two beyond a resolver mint for its answer. A resolve
/// is not accepted here: its resolution moves at `recordSendInventoried`.
/// `resolver` is the export the admitting peer minted for the message's
/// answer, which the answer row takes (`apply.applySend`).
pub fn applyValidatedSend(self: *Session, message: model.Message, inventory: Inventory, resolver: ?model.ExportPosition) !void {
    std.debug.assert(message != .resolve);
    return apply.applySend(self, message, inventory, resolver);
}

pub fn recordSendInventoried(self: *Session, message: model.Message, inventory: Inventory) !void {
    // Admit and validate borrow `message`. A sent resolve is consumed by apply,
    // while every other kind remains owned by the outbound queue.
    var apply_owns_resolution = false;
    errdefer if (message == .resolve and !apply_owns_resolution)
        model.freeResolution(self.allocator, message.resolve.resolution);
    try admitInState(self, message);
    try validate.validateSend(self, message, inventory);
    apply_owns_resolution = true;
    switch (message) {
        .resolve => |resolve| try apply.applySentResolve(self, resolve, inventory),
        else => try apply.applySend(self, message, inventory, null),
    }
}

/// Undo `recordSend` for a deliver that never reached the wire, when the turn
/// that made it failed (ADR-0058): release the export retains it took, which
/// `listSentExports` listed at admission, and retire the outbound answer it
/// installed. The answer position stays spent.
pub fn retractSend(self: *Session, exports: []const model.ExportPosition, answer: ?model.AnswerPosition) void {
    apply.releaseSentExports(self, exports);
    for (exports) |position| @import("forwarding.zig").releaseIfUnmentioned(self, position);
    if (answer) |position| self.abandonOutboundAnswer(position);
}

/// Undo `recordPreparedSend` for a listen that never reached the wire.
pub fn retractPreparedListen(self: *Session, message: model.Message) void {
    std.debug.assert(message == .listen);
    @import("listen_claims.zig").retract(self, message.listen);
    apply.releaseSentMessage(self, message);
}

/// The commit half of the engine's prepare/commit pairs records through
/// here, and nowhere else does. A prepare, in the same turn, created or
/// proved-held every position its message names, reserved its queue seat,
/// and left the session open, so admission is a turn-atomic assertion,
/// validation is the prepare's own construction, and `applySend` below is
/// infallible for the kinds a prepare builds: a listen's wire-delta retain
/// increments rows the prepare established (a found row's `getOrPut` takes
/// no allocation), an export release decrements counts the prepare's own
/// introductions retained, and an answer release retires a row the pending
/// carrier's mint proved live. Every arm then only forgets. `recordSend`'s
/// checks exist because its callers carry no such proof: its GC
/// re-verification may spill fold scratch to the heap, and a commit that has
/// spent its reservations has no valid answer to that arm.
pub fn recordPreparedSend(self: *Session, message: model.Message) void {
    std.debug.assert(self.state == .open);
    switch (message) {
        .listen, .gc_export, .gc_answer => apply.applySend(self, message, .none, null) catch unreachable,
        // Only the kinds the prepare/commit pairs build; a new prepared kind
        // extends this switch with its own infallibility argument.
        else => unreachable,
    }
}

/// Record the session's own outbound `op:gc-exports`: the release paired with
/// a listener fire or a V1.0 resolver callback, and the shortening closure a
/// caller's release carries. Every entry spends a retain the session adopted
/// (`adoptImportRetain`) for this message, so it cannot fail where
/// `recordSend` validates: a caller's release is bounded by
/// `importReleasable`, and these retains sit outside that bound.
pub fn recordSessionImportRelease(self: *Session, gc_export: model.GcExport) void {
    std.debug.assert(self.state == .open);
    apply.applySessionImportRelease(self, gc_export);
}

/// Record one semantic inbound-answer settlement whose identity may be a wire
/// position or a session-local virtual answer. Consumes `resolution` always.
pub fn recordSentResolutionNamed(
    self: *Session,
    answer: model.AnswerName,
    resolution: model.Resolution,
) !void {
    var apply_owns_resolution = false;
    errdefer if (!apply_owns_resolution) model.freeResolution(self.allocator, resolution);
    const inventory = try session.inventory.ofResolution(self, resolution, session.inventory.NoMeter);
    defer inventory.deinit(self.allocator);
    try admitOpen(self);
    try validate.validateSentResolutionNamed(self, answer, resolution, inventory);
    apply_owns_resolution = true;
    try apply.applySentResolutionNamed(self, answer, resolution, inventory);
}

pub fn recordRecv(self: *Session, message: model.Message) !void {
    try admitInState(self, message);
    defer resetRecvScratch(self);
    if (message == .gc_export or message == .gc_answer) return recordGc(self, &message);
    var introduced: validate.IntroducedImports = undefined;
    introduced.init(self.recv_scratch.allocator(), self);
    try validate.validateRecv(self, message, &introduced);
    switch (message) {
        .deliver => |*deliver| try prepareValidatedInboundDeliver(self, deliver, &introduced),
        .resolve => try prepareIntroducedImports(self, &introduced),
        else => {},
    }
    try apply.applyRecv(self, message, &introduced);
}

/// Borrowed-validate / owned-on-retain inbound path. Common message kinds
/// validate and apply directly from the codec-neutral view. GC vectors use one
/// turn-local owned materialization only after their feature gate succeeds.
pub fn recordRecvView(self: *Session, body: model.view.Body) !void {
    try admitInState(self, body);
    defer resetRecvScratch(self);
    if (body == .gc_export or body == .gc_answer) return recordGc(self, &body);
    var introduced: validate.IntroducedImports = undefined;
    introduced.init(self.recv_scratch.allocator(), self);
    try validate.validateRecvView(self, &body, &introduced);
    switch (body) {
        .deliver => |*deliver| try prepareValidatedInboundDeliver(self, deliver, &introduced),
        .resolve => try prepareIntroducedImports(self, &introduced),
        else => {},
    }
    try apply.applyRecvView(self, &body, &introduced);
}

/// GC introduces no imports. Both representations share the feature gate
/// before any copy, then hand the validated release to its owner.
fn recordGc(self: *Session, source: anytype) !void {
    if (!self.features.wire_delta) return error.FeatureNotNegotiated;
    const scratch = self.recv_scratch.allocator();
    const message = if (@TypeOf(source.*) == model.Message) source else &(try source.toOwned(scratch));
    switch (message.*) {
        .gc_export => |release| {
            try gc.validateGcExport(release);
            try gc.checkGcExportDecrement(scratch, &self.exports, release, self.wire_hash_multiplier);
            try apply.releaseExports(self, release);
        },
        .gc_answer => |release| {
            var checked = try gc.checkedAnswers(scratch, &self.inbound_answers, release.positions, self.wire_hash_multiplier);
            defer checked.totals.deinit(scratch);
            try answer_notifications.releaseAnswers(self, &checked);
        },
        else => unreachable,
    }
    self.collectLocalPromiseProjections();
}

/// Validate a borrowed inbound deliver before engine-owned resolver or
/// pipeline mutation. The caller retains `introduced` for the matching apply.
pub fn validateInboundDeliverView(
    self: *Session,
    body: *const model.view.Body,
    introduced: *validate.IntroducedImports,
) !void {
    std.debug.assert(body.* == .deliver);
    try admitInState(self, body.*);
    defer resetRecvScratch(self);
    try validate.validateRecvView(self, body, introduced);
}

/// Reserve every table row the validated deliver may add. The matching apply
/// then performs only bounded lookups, refcount increments, and
/// `putAssumeCapacity`. Allocator refusal cannot split answer installation from
/// introduced-import retention after the engine has accepted the frame.
pub fn prepareValidatedInboundDeliver(
    self: *Session,
    deliver: anytype,
    introduced: *const validate.IntroducedImports,
) !void {
    if (deliver.answer) |answer|
        try self.prepareFreshInboundAnswerNamed(.fromWire(answer));
    try prepareIntroducedImports(self, introduced);
}

/// Reserve and overflow-check the import batch produced by one validation
/// walk. Every mention remains ordered in `introduced.mentions`. This preflight
/// only proves that replaying those increments at commit cannot fail.
pub fn prepareIntroducedImports(
    self: *Session,
    introduced: *const validate.IntroducedImports,
) !void {
    // A message that introduced nothing reserves nothing.
    if (introduced.mentions.count() == 0) return;
    // A row can approach u64 exhaustion only after an infeasible number of
    // prior wire mentions. Keep exact duplicate counting off the ordinary path
    // and allocate it only when this frame's total mention count could possibly
    // overflow at least one held row.
    const mention_count = std.math.cast(u64, introduced.mentions.count()) orelse
        return error.GcUnderflow;
    var needs_exact_counts = false;
    for (introduced.mentions.items()) |position| {
        const held = self.imports.count(position);
        if (mention_count > std.math.maxInt(u64) - held) {
            needs_exact_counts = true;
            break;
        }
    }
    if (needs_exact_counts) {
        // The positions are the peer's words, so the table hashes under the
        // session's secret (ADR-0037).
        var counts: foundation.inline_rows.Table(model.ImportPosition, u64, 8, .wire) = .keyed(self.wire_hash_multiplier);
        defer counts.deinit(introduced.allocator);
        try counts.ensureUnusedCapacity(introduced.allocator, introduced.mentions.count());
        for (introduced.mentions.items()) |position| {
            const gop = counts.getOrPutAssumeCapacity(position);
            if (!gop.found_existing) gop.value_ptr.* = 0;
            gop.value_ptr.* = std.math.add(u64, gop.value_ptr.*, 1) catch
                return error.GcUnderflow;
        }
        var it = counts.iterator();
        while (it.next()) |entry| {
            const held = self.imports.count(entry.key_ptr.*);
            if (entry.value_ptr.* > std.math.maxInt(u64) - held)
                return error.GcUnderflow;
        }
    }
    try self.imports.ensureUnusedCapacity(self.allocator, introduced.seen.count());
}

/// Apply a deliver already accepted by `validateInboundDeliverView`.
pub fn applyValidatedInboundDeliverView(
    self: *Session,
    body: *const model.view.Body,
    introduced: *const validate.IntroducedImports,
) !void {
    std.debug.assert(body.* == .deliver);
    try apply.applyRecvView(self, body, introduced);
}

/// Record the semantic resolve synthesized from a resolver callback deliver.
pub fn recordResolverCallbackResolve(
    self: *Session,
    resolve: model.view.Resolve,
) !void {
    defer resetRecvScratch(self);
    var introduced: validate.IntroducedImports = undefined;
    introduced.init(self.recv_scratch.allocator(), self);
    try validateResolverCallbackResolve(self, resolve, &introduced);
    try prepareIntroducedImports(self, &introduced);
    try applyValidatedResolverCallbackResolve(self, resolve, &introduced);
}

pub fn validateResolverCallbackResolve(
    self: *Session,
    resolve: model.view.Resolve,
    introduced: *validate.IntroducedImports,
) !void {
    const body = model.view.Body{ .resolve = resolve };
    try admitInState(self, body);
    try validate.validateInboundResolve(self, resolve, introduced);
}

pub fn applyValidatedResolverCallbackResolve(
    self: *Session,
    resolve: model.view.Resolve,
    introduced: *const validate.IntroducedImports,
) !void {
    try apply.applyRecvView(self, &.{ .resolve = resolve }, introduced);
}

/// Commit a listener fire whose target, payload, export capacity, and outbound
/// carrier were all prepared before settlement. No failure remains legal. The
/// fire is a deliver with no answer whose `value` argument carries the stored
/// resolution, and `inventory` is that resolution's, with `value` as its root.
pub fn commitPreparedListenerFire(
    self: *Session,
    message: model.Message,
    inventory: Inventory,
    value: *const model.Argument,
) void {
    std.debug.assert(message == .deliver and message.deliver.answer == null);
    std.debug.assert(message.deliver.resolve_me_desc == null);
    // The target is the partner's listener import, which takes no export retain.
    std.debug.assert(message.deliver.target == .far);
    sent_exports.recordMentionsAssumeCapacity(self, inventory, value, true);
}
