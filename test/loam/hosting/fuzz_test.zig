//! HOLDER.bend over two attachments sharing a real store. A staged batch
//! caught a schedule released before the store was idle. The worker
//! scenarios cover a batch already handed to another thread.
const std = @import("std");
const f = @import("fixture.zig");
const corpus = @import("../../support/corpus_seeds.zig");
const equal = std.testing.expectEqual;

const regression_seeds = [_][]const u8{};

test "fuzz: pressure collection ownership follows the attachment asked" {
    const cases = [_][]const u8{
        corpus.seed(&.{ 0, 3, 2, 4, 7, 4, 0, 1 }),
        corpus.seed(&.{ 1, 2, 5, 6, 0, 2, 4 }),
    };
    try std.testing.fuzz({}, run, .{ .corpus = (cases ++ regression_seeds)[0..] });
}

fn run(_: void, smith: *std.testing.Smith) anyerror!void {
    var storage: [24]u8 = undefined;
    const input = storage[0..smith.slice(&storage)];
    if (input.len == 0) return;
    var fixture: f.Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    const store = &fixture.data.store;
    const sibling = try f.hosting.Attachment.create(std.testing.allocator, &fixture.host, store, &f.behaviors, .{});
    defer sibling.destroy() catch unreachable;
    const attachments = [_]*f.hosting.Attachment{ fixture.attached, sibling };
    var stopped = [_]bool{ false, false };
    var holder: ?usize = null;
    var asked = false;
    for (input) |byte| {
        const i = byte & 1;
        const owner = attachments[i];
        switch (byte & 6) {
            0 => {
                try f.refuseWrite(owner);
                if (!stopped[i] and holder == null) holder = i;
            },
            2 => if (asked) {
                try std.testing.expectError(error.Busy, owner.collectAfter(0, 1, 1));
            } else {
                try owner.collectAfter(0, 1, 1);
                holder = i;
                stopped[i] = false;
                asked = true;
            },
            4, 6 => {
                const busy = byte & 2 != 0;
                if (busy) try store.begin();
                try owner.collectStop();
                stopped[i] = true;
                if (busy) {
                    const retained = owner.holdsSchedule();
                    try store.abort();
                    try equal(holder == i, retained);
                    if (holder == i) try owner.advance();
                }
                if (holder == i) {
                    holder = null;
                    asked = false;
                }
            },
            else => unreachable,
        }
        try equal(holder != null, store.schedule != null);
        if (store.schedule) |schedule| try equal(!asked, schedule.own);
        for (attachments, 0..) |attachment, n| try equal(holder == n, attachment.holdsSchedule());
    }
}
