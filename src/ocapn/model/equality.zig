//! Comparing two model values for structural equality.
//!
//! OCapN never puts an equality marker on the wire. The comparison covers the
//! in-memory representation that codecs and session tables hold. It does not
//! canonicalize targets that arrived through different sessions or network
//! paths. Which codec carried the same representation does not matter.
//!
//! The case that matters most is `Reference.far`. ADR-0007's
//! session-pair-uniqueness posture means same-session equality is on
//! `import_position` alone: a `near` or `far` reference is the table row at
//! its position. The object or promise kind beside it is what a peer's frame
//! claimed about that row, and under Cap'n Proto it is a wire bit on every
//! descriptor, so it takes no part in identity. Two mentions of one position
//! are one reference whatever kinds they claim, so a set naming one row
//! twice is refused. Cross-session uniqueness is Host enrollment
//! (`SessionPairExists` / partner-key index), not a collapse of far-ref
//! comparison across sessions. The other arms compare field by field, and
//! promise paths and arguments recurse, so the check is total over the whole
//! tree. (The finer question of what equality *means* for container shapes is
//! a separate conformance concern. The structural groundwork is here.)

const std = @import("std");
const model = @import("mod.zig");

// The recursion ceiling is `model.max_value_depth`, the one shared value-tree
// depth bound. Every tree compared here is one the session validated or one a
// Host walk admitted at that ceiling, so a comparison never reaches past it. A
// deeper tree is unequal and the walk stops, so the stack stays bounded.

// One spine. Every comparison and hash below runs over the borrowed
// `model.view.*` shape, and the owned entry points project through
// `view.*.fromOwned`, the same one-spine pattern `owned.zig` uses for its
// clones. A projection cannot diverge from the borrowed spine, which a second
// hand-mirrored owned spine could. An owned projection is slice-backed and its hints
// are `.projected`, so the lazy-view failure arms (`MalformedView`, the
// materialize allocation) cannot fire on it; that is what licenses the
// `catch unreachable` in the infallible wrappers below.

/// The infallible owned entry points compare values this process built (test
/// fixtures, session-held rows), so they carry no caller budget: the work is
/// bounded by the caller's own tree. Anything partner-influenced goes through
/// the `*Bounded` forms and charges.
const unbounded_visits = std.math.maxInt(usize);

/// Are these two references structurally equal? Different variants are never
/// equal. A `near` or `far` reference compares on its table position alone,
/// and every other variant field by field.
pub fn referencesStructurallyEqual(a: model.Reference, b: model.Reference) bool {
    return argumentsEqual(.{ .reference = a }, .{ .reference = b });
}

/// Locator identity on two `model.PeerLocator` values, the equality axis a
/// `SturdyRef` and a `PeerId` both re-derive. Per OCapN `Locators.md`, the
/// designator and the transport are the only pieces that need to match: two
/// locators that differ only in hints name the same peer, because hints are
/// connection advice, not identity.
pub fn peerLocatorsEqual(a: model.PeerLocator, b: model.PeerLocator) bool {
    return std.mem.eql(u8, a.transport, b.transport) and
        std.mem.eql(u8, a.designator, b.designator);
}

/// Structural equality on two argument value trees. Recurses through lists,
/// sets, tagged values, and nested references. Locator references ignore
/// connection hints. Handoff payloads compare hint entries and their wire
/// form. Runs over the borrowed spine via `fromOwned`.
pub fn argumentsEqual(a: model.Argument, b: model.Argument) bool {
    return equalUnbounded(.fromOwned(&a), .fromOwned(&b));
}

/// The owned entry points' comparison: no scratch and no budget, because
/// both trees are this process's own and the walk is bounded by their size.
fn equalUnbounded(a: model.view.Argument, b: model.view.Argument) bool {
    var budget = CompareBudget.init(unbounded_visits);
    var no_scratch_buf: [0]u8 = .{};
    var no_scratch = std.heap.FixedBufferAllocator.init(&no_scratch_buf);
    return viewArgumentsEqualBounded(
        a,
        b,
        .{ .scratch = no_scratch.allocator(), .budget = &budget },
    ) catch unreachable;
}

/// The budgeted owned comparison, for owned trees that carry partner
/// influence (a stored relayed resolution, an inbound owned fallback). Same
/// spine as `viewArgumentsEqualBounded`. The projection is just cheaper to
/// build.
pub fn argumentsEqualBounded(
    a: *const model.Argument,
    b: *const model.Argument,
    ctx: CompareCtx,
) CompareError!bool {
    return viewArgumentsEqualBounded(.fromOwned(a), .fromOwned(b), ctx);
}

/// The hash of a float, consistent with `float64Equal`. Every NaN bit pattern
/// is one Equal class, so they all fold to one constant. Everything else
/// compares by raw bits and so hashes by raw bits, which keeps `+0.0` and
/// `-0.0` distinct exactly as equality does.
fn float64Hash(x: f64) u64 {
    const nan_class: u64 = 0x7ff8_0000_0000_0001;
    return if (std.math.isNan(x)) nan_class else @bitCast(x);
}

/// Fold a reference into `h`, hashing only the fields
/// `referencesStructurallyEqual`
/// compares. A sturdyref's locator hints are left out because equality leaves
/// them out: two locators differing only in dial advice name the same peer. A
/// promise contributes its answer position. A borrowed sturdyref projects
/// first, so the view walk carries `ProjectError`.
fn hashReference(h: *Hasher, ref: anytype) model.view.ProjectError!void {
    h.update(std.mem.asBytes(&@backingInt(std.meta.activeTag(ref))));
    switch (ref) {
        .near => |x| {
            h.update(std.mem.asBytes(&x.export_position.int()));
        },
        .far => |x| {
            h.update(std.mem.asBytes(&x.import_position.int()));
        },
        .routed => |x| {
            h.update(std.mem.asBytes(&x.id.int()));
            h.update(std.mem.asBytes(&@backingInt(x.kind)));
        },
        .promise => |x| h.update(std.mem.asBytes(&x.answer_position.int())),
        .sturdy => |boxed| {
            const x = if (comptime @TypeOf(boxed) == model.view.LazySturdyRef) try boxed.project() else boxed;
            h.update(x.peer.transport);
            h.update(x.peer.designator);
            h.update(x.swissnum);
        },
        .broken => |x| h.update(x.message),
    }
}

/// Fold a handoff into `h` over fields both `handoffsEqual` and `viewHandoffsEqual`
/// compare. `raw_signed` is excluded for the same reason equality excludes it:
/// it caches a wire encoding, not identity. The signatures are excluded because
/// the borrowed shape spells one as a union rather than bytes. The gift id and
/// recipient key already separate distinct handoffs, and hashing less than
/// equality compares only ever costs a collision.
fn hashHandoff(h: *Hasher, handoff: anytype) void {
    h.update(std.mem.asBytes(&@backingInt(std.meta.activeTag(handoff))));
    switch (handoff) {
        .give => |give| {
            h.update(give.gift_id);
            h.update(give.recipient_key);
        },
        .receive => |receive| {
            h.update(receive.receiving_session);
            h.update(receive.receiving_side);
            h.update(std.mem.asBytes(&receive.handoff_count));
            h.update(receive.signed_give.gift_id);
            h.update(receive.signed_give.recipient_key);
        },
    }
}

/// Structural hash consistent with `argumentsEqual`: two Equal values always
/// hash equal. It is `viewArgumentHash` over the owned projection, so the two
/// shapes share one hasher and one grouping: distinct values that collide
/// under one entry point collide under the other, so a fold that grouped by
/// one hasher can confirm with either comparison. Process-local
/// grouping only (duplicate detection inside one frame). Never a wire
/// artifact.
pub fn argumentHash(arg: model.Argument, budget: *CompareBudget) error{CompareBudgetExhausted}!u64 {
    return viewArgumentHash(.fromOwned(&arg), budget) catch |err| switch (err) {
        // Hashing materializes no hints, and an owned projection has no
        // lazy view to find malformed.
        error.MalformedView => unreachable,
        error.CompareBudgetExhausted => return error.CompareBudgetExhausted,
    };
}

/// Structural hash on a borrowed `view.Argument`, consistent with
/// `viewArgumentsEqualBounded`. A caller grouping by hash must still confirm
/// with that comparison on collision. The `set` and `struct` arms combine
/// their children commutatively, because equality on both is order-independent.
/// That also means a partner can search for two distinct values that hash
/// alike, so confirming is bounded work rather than trusted work.
///
/// The walk is free until it enters a nested set. That set's own uniqueness
/// fold hashes the elements inside it, so each visit from there on reads an
/// element another fold also reads, and it charges `budget` by the bytes it
/// reads. Without the charge, sets nested to the depth cap have their
/// innermost elements hashed once for every enclosing set, and a wire-backed
/// view parses them again each time.
pub fn viewArgumentHash(arg: model.view.Argument, budget: *CompareBudget) HashError!u64 {
    return viewArgumentHashDepth(arg, 0, .first, budget);
}

/// What hashing may fail with: a malformed view, or a partner whose nested
/// sets asked for more repeated hashing than one message is allowed to buy.
pub const HashError = model.view.ProjectError || error{CompareBudgetExhausted};

/// Whether another set's fold also hashes the element being visited.
const Reading = enum { first, repeated };

/// The bytes of one value a repeated visit reads for its one charge. A longer
/// value charges one more visit for each further run of this many, so a large
/// leaf inside nested sets costs what reading it again costs.
const bytes_per_visit = 64;

/// Wyhash that counts what it read, so a repeated reading charges for it.
const Hasher = struct {
    state: std.hash.Wyhash,
    bytes: usize = 0,

    fn update(self: *Hasher, input: []const u8) void {
        self.bytes += input.len;
        self.state.update(input);
    }
};

fn viewArgumentHashDepth(arg: model.view.Argument, depth: usize, reading: Reading, budget: *CompareBudget) HashError!u64 {
    if (depth > model.max_value_depth) return 0;
    if (reading == .repeated) try budget.charge();
    var h: Hasher = .{ .state = .init(@backingInt(arg)) };
    switch (arg) {
        .bytes => |x| h.update(x),
        .symbol => |x| h.update(x),
        .string => |x| h.update(x),
        .keyword => |x| h.update(x),
        .integer => |x| h.update(std.mem.asBytes(&x)),
        .big_integer => |x| {
            h.update(std.mem.asBytes(&x.negative));
            h.update(x.digits);
        },
        .boolean => |x| h.update(std.mem.asBytes(&x)),
        .float64 => |x| h.update(std.mem.asBytes(&float64Hash(x))),
        .reference => |x| try hashReference(&h, x),
        .@"error" => |x| h.update(x.message),
        .handoff => |x| hashHandoff(&h, try x.project()),
        .void => {},
        .list => |items| {
            var it = items.iterator();
            while (try it.next()) |item| {
                const child = try viewArgumentHashDepth(item, depth + 1, reading, budget);
                h.update(std.mem.asBytes(&child));
            }
        },
        .tagged => |tagged| {
            h.update(tagged.tag);
            var it = tagged.value.iterator();
            while (try it.next()) |item| {
                const child = try viewArgumentHashDepth(item, depth + 1, reading, budget);
                h.update(std.mem.asBytes(&child));
            }
        },
        .set => |items| {
            var sum: u64 = 0;
            var it = items.iterator();
            while (try it.next()) |item| sum +%= try viewArgumentHashDepth(item, depth + 1, .repeated, budget);
            h.update(std.mem.asBytes(&sum));
        },
        .@"struct" => |entries| {
            var sum: u64 = 0;
            var it = entries.iterator();
            while (try it.next()) |entry| {
                var eh: Hasher = .{ .state = .init(0) };
                eh.update(entry.key);
                const value_hash = try viewArgumentHashDepth(entry.value, depth + 1, reading, budget);
                eh.update(std.mem.asBytes(&value_hash));
                sum +%= eh.state.final();
                h.bytes += eh.bytes;
            }
            h.update(std.mem.asBytes(&sum));
        },
    }
    if (reading == .repeated) try budget.spend(h.bytes / bytes_per_visit);
    return h.state.final();
}

/// What a borrowed comparison may fail with: a malformed view, an allocation
/// failure materializing lazy hints, or a partner that asked for more
/// comparison work than one message is allowed to buy.
pub const CompareError = model.view.Error || error{CompareBudgetExhausted};

/// The work one inbound message's set checks may spend, in element visits.
///
/// Hashing a nested set's elements again for each set around it charges here
/// (`viewArgumentHash`), and so does every comparison.
///
/// Set equality is multiset equality, so comparing two sets of width N can cost
/// on the order of N² visits, and reordered struct keys can require a scan.
/// Both are quadratic in a partner-chosen width. The elements compared are
/// only ever those a hash grouping already found equal-hashed, and the set
/// hash combines children commutatively, so a partner can build two distinct
/// wide sets that hash alike and buy that quadratic with one frame. The budget
/// makes the work bounded rather than the input trusted: every visit charges,
/// and running out refuses loudly instead of answering slowly.
pub const CompareBudget = struct {
    remaining: usize,

    pub fn init(visits: usize) CompareBudget {
        return .{ .remaining = visits };
    }

    fn charge(self: *CompareBudget) error{CompareBudgetExhausted}!void {
        return self.spend(1);
    }

    fn spend(self: *CompareBudget, visits: usize) error{CompareBudgetExhausted}!void {
        if (self.remaining < visits) return error.CompareBudgetExhausted;
        self.remaining -= visits;
    }
};

/// What a borrowed comparison carries down the tree: `scratch` backs temporary
/// lazy hint lists for handoff comparison, released before return, and `budget`
/// bounds the total work.
pub const CompareCtx = struct {
    scratch: std.mem.Allocator,
    budget: *CompareBudget,
};

/// Structural equality on two borrowed `view.Argument` trees, bounded by the
/// caller's budget.
pub fn viewArgumentsEqualBounded(
    a: model.view.Argument,
    b: model.view.Argument,
    ctx: CompareCtx,
) CompareError!bool {
    return viewArgumentsEqualDepth(a, b, 0, ctx);
}

fn viewArgumentsEqualDepth(
    a: model.view.Argument,
    b: model.view.Argument,
    depth: usize,
    ctx: CompareCtx,
) CompareError!bool {
    if (depth > model.max_value_depth) return false;
    try ctx.budget.charge();
    return switch (a) {
        .bytes => |x| b == .bytes and try bytesEqual(ctx.budget, x, b.bytes),
        .symbol => |x| b == .symbol and try bytesEqual(ctx.budget, x, b.symbol),
        .string => |x| b == .string and try bytesEqual(ctx.budget, x, b.string),
        .keyword => |x| b == .keyword and try bytesEqual(ctx.budget, x, b.keyword),
        .reference => |x| b == .reference and try viewReferencesEqual(x, b.reference, ctx.budget),
        .@"error" => |x| b == .@"error" and try bytesEqual(ctx.budget, x.message, b.@"error".message),
        .handoff => |x| b == .handoff and try viewHandoffsEqual(try x.project(), try b.handoff.project(), ctx),
        .integer => |x| b == .integer and x == b.integer,
        .boolean => |x| b == .boolean and x == b.boolean,
        .float64 => |x| b == .float64 and float64Equal(x, b.float64),
        .void => b == .void,
        .list => |x| b == .list and try viewArgsEqualDepth(.list, x, b.list, depth + 1, ctx),
        .set => |x| b == .set and try viewArgsEqualDepth(.set, x, b.set, depth + 1, ctx),
        .tagged => |x| b == .tagged and try bytesEqual(ctx.budget, x.tag, b.tagged.tag) and
            try viewArgsEqualDepth(.list, x.value, b.tagged.value, depth + 1, ctx),
        .@"struct" => |x| b == .@"struct" and try viewStructsEqualDepth(x, b.@"struct", depth + 1, ctx),
        .big_integer => |x| b == .big_integer and x.negative == b.big_integer.negative and
            try bytesEqual(ctx.budget, x.digits, b.big_integer.digits),
    };
}

/// Compare two byte leaves. A comparison of equal lengths may read every
/// byte, so it charges them at the rate a repeated hash does. Without that a
/// partner buys a long comparison for the price of one visit.
fn bytesEqual(budget: *CompareBudget, a: []const u8, b: []const u8) error{CompareBudgetExhausted}!bool {
    if (a.len != b.len) return false;
    try budget.spend(a.len / bytes_per_visit);
    return std.mem.eql(u8, a, b);
}

fn viewReferencesEqual(
    a: model.view.Reference,
    b: model.view.Reference,
    budget: *CompareBudget,
) CompareError!bool {
    return switch (a) {
        .near => |x| b == .near and x.export_position == b.near.export_position,
        .far => |x| b == .far and x.import_position == b.far.import_position,
        .routed => |x| b == .routed and x.id == b.routed.id and x.kind == b.routed.kind,
        .promise => |x| b == .promise and x.answer_position == b.promise.answer_position,
        .sturdy => |x| b == .sturdy and try lazySturdyRefsEqual(x, b.sturdy, budget),
        .broken => |x| b == .broken and try bytesEqual(budget, x.message, b.broken.message),
    };
}

fn lazySturdyRefsEqual(a: model.view.LazySturdyRef, b: model.view.LazySturdyRef, budget: *CompareBudget) CompareError!bool {
    const x = try a.project();
    const y = try b.project();
    return try bytesEqual(budget, x.peer.transport, y.peer.transport) and
        try bytesEqual(budget, x.peer.designator, y.peer.designator) and
        try bytesEqual(budget, x.swissnum, y.swissnum);
}

/// Equal positions cancel in a multiset. Any surplus on the left must
/// occur at a mismatched position, so only those values need counts.
fn viewArgsEqualDepth(
    comptime kind: enum { list, set },
    a: model.view.Args,
    b: model.view.Args,
    depth: usize,
    ctx: CompareCtx,
) CompareError!bool {
    if (depth > model.max_value_depth) return false;
    const a_len = try a.len();
    const b_len = try b.len();
    if (a_len != b_len) return false;
    var a_it = a.iterator();
    var b_it = b.iterator();
    var i: usize = 0;
    while (try a_it.next()) |x| : (i += 1) {
        const y = (try b_it.next()) orelse return false;
        if (try viewArgumentsEqualDepth(x, y, depth, ctx)) continue;
        if (kind == .list or a_len == 1) return false;
        const right = try countOtherMatches(b, x, i, depth, ctx);
        if (right == 0 or right != 1 + try countOtherMatches(a, x, i, depth, ctx)) return false;
    }
    return (try b_it.next()) == null;
}

/// At the skipped position the left value is the needle and the right
/// value already compared unequal. Recursing on the needle itself would
/// double the work at every level of a nested singleton set.
fn countOtherMatches(
    items: model.view.Args,
    needle: model.view.Argument,
    skip: usize,
    depth: usize,
    ctx: CompareCtx,
) CompareError!usize {
    var it = items.iterator();
    var count: usize = 0;
    var i: usize = 0;
    while (try it.next()) |item| : (i += 1) {
        if (i != skip and try viewArgumentsEqualDepth(needle, item, depth, ctx)) count += 1;
    }
    return count;
}

fn viewStructsEqualDepth(
    a: model.view.StructEntries,
    b: model.view.StructEntries,
    depth: usize,
    ctx: CompareCtx,
) CompareError!bool {
    if (depth > model.max_value_depth) return false;
    const a_len = try a.len();
    const b_len = try b.len();
    if (a_len != b_len) return false;
    var a_it = a.iterator();
    var b_it = b.iterator();
    while (try a_it.next()) |entry| {
        const peer = try b_it.next() orelse return false;
        try ctx.budget.charge();
        const other = if (try bytesEqual(ctx.budget, entry.key, peer.key))
            peer.value
        else
            try findViewEntry(b, entry.key, ctx) orelse return false;
        if (!try viewArgumentsEqualDepth(entry.value, other, depth, ctx)) return false;
    }
    return (try b_it.next()) == null;
}

/// Different codecs can order keys differently. Charge each fallback visit.
fn findViewEntry(
    entries: model.view.StructEntries,
    key: []const u8,
    ctx: CompareCtx,
) CompareError!?model.view.Argument {
    var it = entries.iterator();
    while (try it.next()) |entry| {
        try ctx.budget.charge();
        if (try bytesEqual(ctx.budget, entry.key, key)) return entry.value;
    }
    return null;
}

fn viewHandoffsEqual(a: model.view.Handoff, b: model.view.Handoff, ctx: CompareCtx) CompareError!bool {
    const budget = ctx.budget;
    return switch (a) {
        .give => |x| b == .give and try viewGiveEqual(x, b.give, ctx),
        .receive => |x| b == .receive and
            try bytesEqual(budget, x.receiving_session, b.receive.receiving_session) and
            try bytesEqual(budget, x.receiving_side, b.receive.receiving_side) and
            x.handoff_count == b.receive.handoff_count and
            try viewGiveEqual(x.signed_give, b.receive.signed_give, ctx) and
            x.signature.eql(b.receive.signature),
    };
}

fn viewGiveEqual(a: model.view.HandoffGive, b: model.view.HandoffGive, ctx: CompareCtx) CompareError!bool {
    const budget = ctx.budget;
    return try bytesEqual(budget, a.recipient_key, b.recipient_key) and
        try bytesEqual(budget, a.exporter.transport, b.exporter.transport) and
        try bytesEqual(budget, a.exporter.designator, b.exporter.designator) and
        try bytesEqual(budget, a.gifter_exporter_session, b.gifter_exporter_session) and
        try bytesEqual(budget, a.gifter_side, b.gifter_side) and
        try bytesEqual(budget, a.gift_id, b.gift_id) and
        a.signature.eql(b.signature) and
        // Last, since only the hints are copied to be compared.
        try viewHintsEqual(a.exporter.hints, b.exporter.hints, ctx);
}

fn materializeBorrowedHints(
    hints: model.view.BorrowedHints,
    scratch: std.mem.Allocator,
) model.view.Error!model.Hints {
    return switch (hints) {
        .empty => |wf| .{ .wire_form = wf },
        .projected => |h| h,
        .lazy => |l| try l.list.vtable.materialize(scratch, l.list, l.wire_form),
    };
}

/// Each list charges its entries and their bytes as soon as it is in hand,
/// the first before the second is read. A lazy list is copied to be read, so
/// the copy a partner has not paid for is never more than one list.
fn viewHintsEqual(
    a: model.view.BorrowedHints,
    b: model.view.BorrowedHints,
    ctx: CompareCtx,
) CompareError!bool {
    if (a.wireForm() != b.wireForm()) return false;
    const scratch = ctx.scratch;
    const ah = try materializeBorrowedHints(a, scratch);
    // Only a lazy projection allocates. Release it here, including when the
    // second materialization refuses, without freeing borrowed owned hints.
    defer if (a == .lazy) model.freeHints(scratch, ah);
    try ctx.budget.spend(hintVisits(ah));
    const bh = try materializeBorrowedHints(b, scratch);
    defer if (b == .lazy) model.freeHints(scratch, bh);
    try ctx.budget.spend(hintVisits(bh));
    return hintsEqual(ah, bh);
}

fn hintVisits(hints: model.Hints) usize {
    var bytes: usize = 0;
    for (hints.entries) |entry| bytes += entry.name.len + switch (entry.value) {
        .string, .bytes => |value| value.len,
        .boolean, .integer => 0,
    };
    return hints.entries.len + bytes / bytes_per_visit;
}

/// Pass-Invariant `Float64` equality (Model.md § Pass Invariant Equality): the
/// `Object.is` axis, *not* IEEE `==`. Two distinctions matter and IEEE `==` gets
/// both wrong: every NaN bit-pattern is Equal to every other NaN (IEEE: never),
/// and `+0.0` is *not* Equal to `-0.0` (IEEE: equal). So NaN is collapsed to a
/// single Equal class and the remaining values compare by raw bits, which keeps
/// the sign-zero distinction the spec requires for round-trip JSON invariance.
fn float64Equal(x: f64, y: f64) bool {
    const x_is_nan = std.math.isNan(x);
    const y_is_nan = std.math.isNan(y);
    if (x_is_nan or y_is_nan) return x_is_nan and y_is_nan;
    return @as(u64, @bitCast(x)) == @as(u64, @bitCast(y));
}

/// Structural equality on two owned handoffs, over the same spine as the
/// borrowed comparison.
pub fn handoffsEqual(a: model.Handoff, b: model.Handoff) bool {
    return equalUnbounded(.{ .handoff = .fromOwned(&a) }, .{ .handoff = .fromOwned(&b) });
}

fn hintsEqual(a: model.Hints, b: model.Hints) bool {
    if (a.wire_form != b.wire_form or a.entries.len != b.entries.len) return false;
    for (a.entries, b.entries) |ae, be| {
        if (!std.mem.eql(u8, ae.name, be.name)) return false;
        if (!ae.value.eql(be.value)) return false;
    }
    return true;
}
