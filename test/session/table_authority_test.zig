//! Witness for `table_authority_laws`: a frame names only a row the session
//! tables hold.
//!
//! Every history of up to seven steps runs on a fresh session in each
//! profile, for an export, an import, and an answer position. After each
//! step the session's verdict and its row must equal what the accepted
//! steps account for.

const std = @import("std");
const glowcap = @import("glowcap");

const model = glowcap.ocapn.model;
const session = glowcap.ocapn.session;

const Step = enum { mention, release, call };
const steps = [_]Step{ .mention, .release, .call };
const longest_history = 7;

const imported: model.ImportPosition = .from(3);
const exported: model.ExportPosition = .from(7);

/// The owner mentions its export as an argument of a call it sends.
fn mention(s: *session.Session) !void {
    try s.recordSend(.{ .deliver = .{
        .target = .{ .far = .{ .import_position = imported } },
        .args = &.{.{ .reference = .{ .near = .{ .export_position = exported } } }},
    } });
}

/// The partner gives back one mention.
fn release(s: *session.Session) !void {
    try s.recordRecv(.{ .gc_export = .{ .positions = &.{exported.int()}, .deltas = &.{1} } });
}

/// The partner calls the export.
fn call(s: *session.Session) !void {
    try s.recordRecv(.{ .deliver = .{
        .target = .{ .near = .{ .export_position = exported } },
        .args = &.{},
    } });
}

fn runHistory(profile: model.CaptpVersion, history: []const Step) !void {
    var s = session.Session.initWith(std.testing.allocator, .{ .captp_version = profile });
    defer s.deinit();
    try s.registerImport(imported);
    try s.reserveExport(exported);
    // The owner's own hold on the row is not a mention the partner holds.
    const baseline = s.exportRefcount(exported);

    var held: u64 = 0;
    for (history) |step| {
        switch (step) {
            .mention => {
                try mention(&s);
                held += 1;
            },
            .release => if (held == 0) {
                try std.testing.expectError(error.GcUnderflow, release(&s));
            } else {
                try release(&s);
                held -= 1;
            },
            .call => if (held == 0) {
                try std.testing.expectError(error.InvalidReference, call(&s));
            } else {
                try call(&s);
            },
        }
        try std.testing.expectEqual(baseline + held, s.exportRefcount(exported));
    }
}

/// Every history of `longest_history` steps. Each run checks every prefix.
const Histories = struct {
    index: usize = 0,
    steps: [longest_history]Step = undefined,

    fn next(self: *Histories) ?[]const Step {
        var total: usize = 1;
        for (0..longest_history) |_| total *= steps.len;
        if (self.index == total) return null;
        var rest = self.index;
        for (&self.steps) |*step| {
            step.* = steps[rest % steps.len];
            rest /= steps.len;
        }
        self.index += 1;
        return &self.steps;
    }
};

test "a partner calls only an export it was given and has not given back, for every short history" {
    for ([_]model.CaptpVersion{ .v1_0, .next }) |profile| {
        var histories: Histories = .{};
        while (histories.next()) |history| try runHistory(profile, history);
    }
}

test "a partner that was given nothing cannot name an export by guessing its position" {
    for ([_]model.CaptpVersion{ .v1_0, .next }) |profile| {
        var s = session.Session.initWith(std.testing.allocator, .{ .captp_version = profile });
        defer s.deinit();
        for ([_]u64{ 1, 2, 7, 1 << 32, std.math.maxInt(u64) }) |position| {
            try std.testing.expectError(error.InvalidReference, s.recordRecv(.{ .deliver = .{
                .target = .{ .near = .{ .export_position = .from(position) } },
                .args = &.{},
            } }));
        }
    }
}

const partner_export: model.ImportPosition = .from(5);
const bootstrap: model.Reference = .{ .near = .{ .export_position = .from(session.bootstrap_position) } };

/// The same history from the other side: the partner mentions one of its
/// exports, and this peer calls it and gives mentions back.
fn runImportHistory(profile: model.CaptpVersion, history: []const Step) !void {
    var s = session.Session.initWith(std.testing.allocator, .{ .captp_version = profile });
    defer s.deinit();

    var held: u64 = 0;
    for (history) |step| {
        const outcome = switch (step) {
            .mention => s.recordRecv(.{ .deliver = .{
                .target = bootstrap,
                .args = &.{.{ .reference = .{ .far = .{ .import_position = partner_export } } }},
            } }),
            .release => s.recordSend(.{ .gc_export = .{ .positions = &.{partner_export.int()}, .deltas = &.{1} } }),
            .call => s.recordSend(.{ .deliver = .{
                .target = .{ .far = .{ .import_position = partner_export } },
                .args = &.{},
            } }),
        };
        switch (step) {
            .mention => {
                try outcome;
                held += 1;
            },
            .release => if (held == 0) {
                try std.testing.expectError(error.GcUnderflow, outcome);
            } else {
                try outcome;
                held -= 1;
            },
            .call => if (held == 0) {
                try std.testing.expectError(error.InvalidReference, outcome);
            } else try outcome,
        }
        try std.testing.expectEqual(held, s.importRefcount(partner_export));
    }
}

test "a peer calls only an import it was given and has not given back, for every short history" {
    for ([_]model.CaptpVersion{ .v1_0, .next }) |profile| {
        var histories: Histories = .{};
        while (histories.next()) |history| try runImportHistory(profile, history);
    }
}

const asked: model.AnswerPosition = .from(9);

/// One answer position. The partner asks a question there, sends calls to
/// its answer, and retires it.
fn runAnswerHistory(profile: model.CaptpVersion, history: []const Step) !void {
    var s = session.Session.initWith(std.testing.allocator, .{ .captp_version = profile });
    defer s.deinit();

    var live = false;
    var resolver: u64 = 100;
    for (history) |step| {
        const outcome = switch (step) {
            .mention => ask: {
                resolver += 1;
                break :ask s.recordRecv(.{ .deliver = .{
                    .target = bootstrap,
                    .args = &.{},
                    .answer = asked,
                    .resolve_me_desc = .{ .far = model.FarRef.object(resolver) },
                } });
            },
            .release => s.recordRecv(.{ .gc_answer = .{ .positions = &.{asked.int()} } }),
            .call => s.recordRecv(.{ .deliver = .{
                .target = .{ .promise = .{ .answer_position = asked } },
                .args = &.{},
            } }),
        };
        switch (step) {
            .mention => if (live) {
                try std.testing.expectError(error.UnexpectedMessage, outcome);
            } else {
                try outcome;
                live = true;
            },
            .release => if (live) {
                try outcome;
                live = false;
            } else try std.testing.expectError(error.GcUnderflow, outcome),
            .call => if (live) try outcome else try std.testing.expectError(error.InvalidReference, outcome),
        }
    }
}

test "a partner sends to an answer only while its own question there is live, for every short history" {
    for ([_]model.CaptpVersion{ .v1_0, .next }) |profile| {
        var histories: Histories = .{};
        while (histories.next()) |history| try runAnswerHistory(profile, history);
    }
}
