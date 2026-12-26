//! A stored resolution holds the import rows it names (ADR-0070): a release
//! naming a held row stays off the wire and with the table, a caller's as the
//! session's and the session's as held back, and the retains leave when the
//! last hold does. A Host handle lifted while every retain is held back takes
//! one back. `Session.wireRelease` decides what a frame carries.

const std = @import("std");
const glowcap = @import("glowcap");

const model = glowcap.ocapn.model;
const session = glowcap.ocapn.session;

fn position(value: u64) model.ImportPosition {
    return .from(value);
}

test "a caller's release of a held row stays with the table until the hold leaves" {
    var s = session.Session.init(std.testing.allocator);
    defer s.deinit();
    try s.registerImport(position(9));
    try s.registerImport(position(9));
    s.imports.hold(position(9));

    try s.imports.decrement(position(9), 1);
    try std.testing.expectEqual(@as(u64, 2), s.importRefcount(position(9)));
    try std.testing.expectEqual(@as(u64, 1), s.importReleasable(position(9)));
    try std.testing.expectEqual(@as(u64, 1), s.imports.sessionHeld(position(9)));

    // The hold leaves with the retain it kept back, which the session releases.
    try std.testing.expectEqual(@as(u64, 1), s.imports.releaseHold(position(9)));
    try std.testing.expect(!s.imports.isHeld(position(9)));
    s.imports.releaseSessionHeld(position(9), 1);
    try std.testing.expectEqual(@as(u64, 1), s.importRefcount(position(9)));
    try s.imports.decrement(position(9), 1);
    try std.testing.expect(!s.holdsImport(position(9)));
}

test "a caller's release past the releasable count underflows on a held row too" {
    var s = session.Session.init(std.testing.allocator);
    defer s.deinit();
    try s.registerImport(position(9));
    s.imports.hold(position(9));
    try std.testing.expectError(error.GcUnderflow, s.imports.decrement(position(9), 2));
    try std.testing.expectEqual(@as(u64, 1), s.importReleasable(position(9)));
}

test "the session's own release of a held row is held back" {
    var s = session.Session.init(std.testing.allocator);
    defer s.deinit();
    try s.retainImportForSession(position(9));
    s.imports.hold(position(9));

    s.imports.releaseSessionHeld(position(9), 1);
    try std.testing.expectEqual(@as(u64, 1), s.importRefcount(position(9)));
    try std.testing.expectEqual(@as(u64, 1), s.imports.releaseHold(position(9)));
    s.imports.releaseSessionHeld(position(9), 1);
    try std.testing.expect(!s.holdsImport(position(9)));
}

test "a second hold keeps the retains until it leaves as well" {
    var s = session.Session.init(std.testing.allocator);
    defer s.deinit();
    try s.registerImport(position(9));
    s.imports.hold(position(9));
    s.imports.hold(position(9));
    try s.imports.decrement(position(9), 1);
    try std.testing.expectEqual(@as(u64, 0), s.imports.releaseHold(position(9)));
    try std.testing.expect(s.imports.isHeld(position(9)));
    try std.testing.expectEqual(@as(u64, 1), s.imports.releaseHold(position(9)));
}

test "a rolled back retain leaves a held row live and retires an unheld one" {
    var s = session.Session.init(std.testing.allocator);
    defer s.deinit();
    try s.registerImport(position(9));
    s.releaseImportRetain(position(9));
    try std.testing.expect(!s.holdsImport(position(9)));

    try s.registerImport(position(11));
    try s.registerImport(position(11));
    s.imports.hold(position(11));
    s.releaseImportRetain(position(11));
    try std.testing.expectEqual(@as(u64, 1), s.importRefcount(position(11)));
    try std.testing.expect(s.imports.isHeld(position(11)));
}

test "a Host handle lifted from a fully held-back row takes one retain back" {
    var s = session.Session.init(std.testing.allocator);
    defer s.deinit();
    try s.registerImport(position(9));
    s.imports.hold(position(9));
    try s.imports.decrement(position(9), 1);
    try std.testing.expectEqual(@as(u64, 0), s.importReleasable(position(9)));

    _ = try s.noteHostCapability(position(9), 7);
    try std.testing.expectEqual(@as(u64, 1), s.importReleasable(position(9)));
    // The hold owes nothing: the handle's release is a caller's again.
    try std.testing.expectEqual(@as(u64, 0), s.imports.releaseHold(position(9)));
    try s.imports.decrement(position(9), 1);
    try std.testing.expect(!s.holdsImport(position(9)));
}

test "undoing a Host handle lifted from a held-back row returns the retain to the hold" {
    var s = session.Session.init(std.testing.allocator);
    defer s.deinit();
    try s.registerImport(position(9));
    s.imports.hold(position(9));
    try s.imports.decrement(position(9), 1);

    const took = try s.noteHostCapability(position(9), 7);
    try std.testing.expect(took);
    s.releaseHostCapabilityRetains(position(9), 7, 1);
    s.forgetHostCapability(position(9), 7);
    s.restoreHostCapabilityHeldBack(position(9));
    try std.testing.expectEqual(@as(u64, 0), s.importReleasable(position(9)));
    try std.testing.expectEqual(@as(?u64, null), if (s.hostImportIdentity(position(9))) |identity| identity.ref else null);
    // The hold owes the retain it owed before the handle existed.
    try std.testing.expectEqual(@as(u64, 1), s.imports.releaseHold(position(9)));
}

test "a release reaches the wire whole, not at all, or without its held entries" {
    const allocator = std.testing.allocator;
    var s = session.Session.init(allocator);
    defer s.deinit();
    try s.registerImport(position(9));
    try s.registerImport(position(11));
    try s.registerImport(position(13));
    s.imports.hold(position(11));

    try std.testing.expectEqual(session.WireRelease.all, try s.wireRelease(allocator, .{ .positions = &.{ 9, 13 }, .deltas = &.{ 1, 1 } }));
    try std.testing.expectEqual(session.WireRelease.none, try s.wireRelease(allocator, .{ .positions = &.{11}, .deltas = &.{1} }));

    const some = try s.wireRelease(allocator, .{ .positions = &.{ 9, 11, 13 }, .deltas = &.{ 1, 1, 2 } });
    defer some.deinit(allocator);
    try std.testing.expectEqualSlices(u64, &.{ 9, 13 }, some.some.positions);
    try std.testing.expectEqualSlices(u64, &.{ 1, 2 }, some.some.deltas);
}

test "a stored value naming one import twice holds it twice and releases it once" {
    var s = session.Session.init(std.testing.allocator);
    defer s.deinit();
    try s.registerImport(position(9));
    const batch = (try session.ImportRelease.prepareForValue(&s, .{ .@"struct" = &.{
        .{ .key = "a", .value = .{ .reference = .{ .far = model.FarRef.object(9) } } },
        .{ .key = "b", .value = .{ .reference = .{ .far = model.FarRef.object(9) } } },
    } })).?;
    defer batch.destroy(&s);
    batch.take(&s);
    try std.testing.expectEqual(@as(u64, 2), s.imports.holds(position(9)));

    try s.imports.decrement(position(9), 1);
    batch.settle(&s);
    try std.testing.expect(!s.imports.isHeld(position(9)));
    const release = batch.release();
    try std.testing.expectEqualSlices(u64, &.{9}, release.positions);
    try std.testing.expectEqualSlices(u64, &.{1}, release.deltas);
    s.imports.releaseSessionHeld(position(9), 1);
    try std.testing.expect(!s.holdsImport(position(9)));
}

test "a Host handle lifted from a parked introduced mention takes the parked retain back" {
    var s = session.Session.init(std.testing.allocator);
    defer s.deinit();
    try s.registerImport(position(9));
    s.imports.hold(position(9));
    s.imports.parkForResolution(position(9));
    try std.testing.expectEqual(@as(u64, 0), s.importReleasable(position(9)));
    try std.testing.expectEqual(@as(u64, 1), s.imports.sessionHeld(position(9)));

    _ = try s.noteHostCapability(position(9), 7);
    try std.testing.expectEqual(@as(u64, 1), s.importReleasable(position(9)));
    try std.testing.expectEqual(@as(u64, 0), s.imports.sessionHeld(position(9)));
    // The hold owes nothing: the handle's release is a caller's again.
    try std.testing.expectEqual(@as(u64, 0), s.imports.releaseHold(position(9)));
    try s.imports.decrement(position(9), 1);
    try std.testing.expect(!s.holdsImport(position(9)));
}

test "a canonical raw-route copy pins its import without claiming the caller's wire retain" {
    var s = session.Session.init(std.testing.allocator);
    defer s.deinit();
    try s.registerImport(position(9));
    try s.noteHostCapabilityHold(position(9), 7);
    try std.testing.expectEqual(@as(u64, 0), s.hostImportIdentity(position(9)).?.lifted_retains);
    try std.testing.expectEqual(@as(u64, 1), s.importReleasable(position(9)));
    try s.imports.decrement(position(9), 1);
    try std.testing.expect(s.holdsImport(position(9)));
    try std.testing.expectEqual(@as(u64, 0), s.importReleasable(position(9)));

    // A subsequent real wire observation reuses the memo and contributes only
    // its own wire retain. Releasing it cannot spend the raw caller's pin.
    try s.registerImport(position(9));
    try s.claimHostCapabilityRetain(position(9), 7);
    try std.testing.expectEqual(@as(u64, 1), s.hostImportIdentity(position(9)).?.lifted_retains);
    try s.imports.decrement(position(9), 1);
    s.releaseHostCapabilityRetains(position(9), 7, 1);
    s.forgetHostCapability(position(9), 7);
    // Exact-identity retirement is idempotent: no double queue on teardown.
    s.forgetHostCapability(position(9), 7);
    const outbox = s.import_release_outbox.?;
    const batch = outbox.head.?;
    try std.testing.expect(batch.next == null);
    batch.settle(&s);
    try std.testing.expectEqualSlices(u64, &.{2}, batch.release().deltas);
    s.imports.releaseSessionHeld(position(9), 2);
    outbox.removeHead(&s);
    try std.testing.expect(!s.holdsImport(position(9)));
    try std.testing.expectEqual(@as(usize, 0), outbox.active_batches);
}

test "canonical raw-route pin preparation rolls back every allocation and teardown owns live pins" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, prepareCanonicalPin, .{});
}

fn prepareCanonicalPin(allocator: std.mem.Allocator) !void {
    var s = session.Session.init(allocator);
    defer s.deinit();
    try s.registerImport(position(9));
    s.noteHostCapabilityHold(position(9), 7) catch |err| {
        try std.testing.expect(s.hostImportIdentity(position(9)) == null);
        try std.testing.expectEqual(@as(u64, 0), s.imports.holds(position(9)));
        try std.testing.expectEqual(@as(u64, 1), s.importReleasable(position(9)));
        if (s.import_release_outbox) |outbox| try std.testing.expectEqual(@as(usize, 0), outbox.active_batches);
        return err;
    };
    try std.testing.expectEqual(@as(u64, 1), s.imports.holds(position(9)));
    // Session teardown readies the memo's batch before destroying its outbox.
}

test "the Host release snapshot names one incarnation even after position reuse" {
    var s = session.Session.init(std.testing.allocator);
    defer s.deinit();
    const pos = position(9);
    try s.registerImport(pos);
    try s.noteForeignRouteId(pos, .from(31));
    try std.testing.expect(s.hostImportIdentity(pos) == null);
    _ = try s.noteHostCapability(pos, 7);
    const original = s.hostImportIdentity(pos).?;
    try s.imports.decrement(pos, 1);
    try s.registerImport(pos);
    _ = try s.noteHostCapability(pos, 8);
    const replacement = s.hostImportIdentity(pos).?;
    try std.testing.expectEqual(@as(u64, 7), original.ref);
    try std.testing.expectEqual(@as(u64, 1), original.lifted_retains);
    try std.testing.expectEqual(@as(u64, 31), original.route_id.?.int());
    try std.testing.expectEqual(@as(u64, 8), replacement.ref);
    try std.testing.expect(replacement.route_id == null);
}
