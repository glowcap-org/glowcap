//! The methods a Rooms client sends, the object each is sent to, and whether
//! the partner answers it. Every generated projection reads its verb constants
//! and per-target verb lists from this table.

const std = @import("std");
const Token = @import("../rooms_protocol.zig").Token;
const Fields = @import("../rooms_protocol.zig").Fields;

/// A method a client sends, and whether the partner answers it. A verb that
/// answers is sent and awaited. One that does not is told. One name may be a
/// verb on more than one target, as `leave` is on the seat and on the room's
/// entrance, and each row says what that target does with it.
pub const Verb = struct {
    name: []const u8,
    replies: bool,
    on: Target,
    /// The arguments, for a verb whose arguments the table declares.
    args: ?Fields = null,

    pub const Target = enum { directory, room, membership, inbox };
};

pub const verbs = [_]Verb{
    .{ .name = Token.open.wire(), .replies = true, .on = .directory },
    .{ .name = Token.enter.wire(), .replies = true, .on = .directory },
    .{ .name = Token.list_publications.wire(), .replies = true, .on = .directory },
    .{ .name = Token.named_publications.wire(), .replies = true, .on = .directory },
    .{ .name = Token.watch_publications.wire(), .replies = true, .on = .directory },
    .{ .name = Token.unwatch_publications.wire(), .replies = true, .on = .directory },
    .{ .name = Token.register.wire(), .replies = true, .on = .directory },
    .{ .name = Token.introduce.wire(), .replies = true, .on = .directory },
    .{ .name = Token.member_registration.wire(), .replies = true, .on = .directory },
    .{ .name = Token.subscribe.wire(), .replies = true, .on = .room, .args = .subscribe_args },
    // The entrance's `leave` ends the seat one join took, named by that join's
    // token, for a join whose answer was lost.
    .{ .name = Token.leave.wire(), .replies = true, .on = .room, .args = .entrance_leave_args },
    .{ .name = Token.post.wire(), .replies = true, .on = .membership },
    .{ .name = Token.leave.wire(), .replies = true, .on = .membership },
    .{ .name = Token.typing.wire(), .replies = false, .on = .membership },
    .{ .name = Token.away.wire(), .replies = true, .on = .membership },
    .{ .name = Token.set_profile.wire(), .replies = true, .on = .membership },
    .{ .name = Token.room_members.wire(), .replies = true, .on = .membership },
    .{ .name = Token.notify.wire(), .replies = false, .on = .inbox },
    .{ .name = Token.dm.wire(), .replies = true, .on = .inbox },
};

/// The verbs on one target, for the tables that list a target's verbs.
pub fn verbsOn(comptime target: Verb.Target) []const Verb {
    // A container constant, one per target, so the slice returned outlives
    // this call. A `comptime` block's local would not.
    return &struct {
        const picked = blk: {
            var count: usize = 0;
            for (verbs) |verb| {
                if (verb.on == target) count += 1;
            }
            var out: [count]Verb = undefined;
            var i: usize = 0;
            for (verbs) |verb| {
                if (verb.on == target) {
                    out[i] = verb;
                    i += 1;
                }
            }
            break :blk out;
        };
    }.picked;
}

/// Each verb name once, in the order the table first names it, for the
/// constants every language declares by name.
pub const verb_names = blk: {
    var count: usize = 0;
    for (verbs, 0..) |verb, i| {
        if (firstNamed(verb.name, i)) count += 1;
    }
    var out: [count][]const u8 = undefined;
    var at: usize = 0;
    for (verbs, 0..) |verb, i| {
        if (firstNamed(verb.name, i)) {
            out[at] = verb.name;
            at += 1;
        }
    }
    break :blk out;
};

fn firstNamed(comptime name: []const u8, comptime at: usize) bool {
    for (verbs[0..at]) |earlier| {
        if (std.mem.eql(u8, earlier.name, name)) return false;
    }
    return true;
}

comptime {
    // A name may repeat across targets, never on one target, because a
    // target's list would then say two things about one verb.
    for (verbs, 0..) |verb, i| {
        for (verbs[0..i]) |earlier| {
            if (earlier.on == verb.on and std.mem.eql(u8, earlier.name, verb.name))
                @compileError("verb " ++ verb.name ++ " is declared twice on one target");
        }
    }
}

test "the entrance and the seat both answer leave, and its constant is declared once" {
    var on_room = false;
    for (verbsOn(.room)) |verb| on_room = on_room or (std.mem.eql(u8, verb.name, "leave") and verb.replies);
    var on_seat = false;
    for (verbsOn(.membership)) |verb| on_seat = on_seat or (std.mem.eql(u8, verb.name, "leave") and verb.replies);
    try std.testing.expect(on_room and on_seat);
    var named: usize = 0;
    for (verb_names) |name| {
        if (std.mem.eql(u8, name, "leave")) named += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), named);
}

test "the entrance leave names a seat by the token its join carried" {
    var join: ?@import("../rooms_protocol.zig").Field = null;
    var leave: ?@import("../rooms_protocol.zig").Field = null;
    for (verbsOn(.room)) |verb| {
        const args = (verb.args orelse continue).fields();
        if (std.mem.eql(u8, verb.name, "subscribe")) join = args[2];
        if (std.mem.eql(u8, verb.name, "leave")) leave = args[0];
    }
    try std.testing.expectEqualStrings(join.?.name, leave.?.name);
    try std.testing.expectEqual(join.?.ty, leave.?.ty);
}
