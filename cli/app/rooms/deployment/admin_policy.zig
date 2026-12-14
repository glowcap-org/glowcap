//! One management request comes from a retained peer line. Its authority
//! comes from the same direct opening in two independent session snapshots.
const std = @import("std");
const members = @import("members.zig");
const Allocator = std.mem.Allocator;

pub const Request = struct {
    id: u64,
    dm: []const u8 = "",
    text: []const u8 = "",
};

const Notice = struct {
    kind: []const u8,
    author: ?[]const u8 = null,
    text: ?[]const u8 = null,
    marker: ?struct { id: u64, change: []const u8 = "" } = null,
    act: ?std.json.Value = null,
    place: ?std.json.Value = null,
};

const Entry = struct {
    id: u64,
    event: ?struct {
        target: struct { kind: []const u8, id: []const u8 },
        notice: Notice,
    } = null,
    files: ?[]const std.json.Value = null,
};

// A tick may include a full page of unrelated messages. Interpret just the
// journal head, leaving every later row to its own authorization decision.
const Head = struct {
    row: ?Entry,

    pub fn jsonParse(gpa: Allocator, source: anytype, options: std.json.ParseOptions) !Head {
        if (try source.next() != .array_begin) return error.UnexpectedToken;
        const row = if (try source.peekNextTokenType() == .array_end) null else try std.json.innerParse(Entry, gpa, source, options);
        while (try source.peekNextTokenType() != .array_end) try source.skipValue();
        _ = try source.next();
        return .{ .row = row };
    }
};

/// Supply a per-tick arena. A null request means the inbox is empty.
/// An empty DM identifies a row to dismiss without executing or replying.
pub fn next(gpa: Allocator, json: []const u8) !?Request {
    const Tick = struct {
        ok: bool = true,
        gap: ?std.json.Value = null,
        pending: Head,
    };
    const tick = try std.json.parseFromSliceLeaky(Tick, gpa, json, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    if (!tick.ok) return error.AdminInboxUnavailable;
    if (tick.gap != null) return error.AdminInboxGap;
    const row = tick.pending.row orelse return null;
    if (row.id == 0) return error.InvalidJournalId;
    const skip: Request = .{ .id = row.id };
    const event = row.event orelse return skip;
    if (!std.mem.eql(u8, event.target.kind, "direct") or event.target.id.len == 0) return skip;
    const notice = event.notice;
    if (!std.mem.eql(u8, notice.kind, "line") or !std.mem.eql(u8, notice.author orelse "", "peer")) return skip;
    const marker = notice.marker orelse return skip;
    if (marker.id == 0 or !std.mem.eql(u8, marker.change, "said")) return skip;
    if (notice.act != null or notice.place != null or (row.files orelse return skip).len != 0) return skip;
    const text = notice.text orelse return skip;
    if (text.len == 0) return skip;
    return .{ .id = row.id, .dm = event.target.id, .text = text };
}

const Directory = struct {
    id: []const u8,
    home: bool = false,
    assignedNick: ?[]const u8 = null,
};

const Conversation = struct {
    kind: []const u8,
    id: []const u8,
    peer: ?[]const u8 = null,
    closed: bool = true,
    directory: ?[]const u8 = null,
    openings: []const []const u8 = &.{},
    introduction: ?struct { opening: []const u8 } = null,
};

fn validOpening(opening: []const u8) bool {
    // The CLI uses 128 bits in hex. The browser uses UUID text.
    if (opening.len == 32) {
        for (opening) |c| if (!std.ascii.isHex(c)) return false;
        return true;
    }
    if (opening.len != 36) return false;
    for (opening, 0..) |c, i| switch (i) {
        8, 13, 18, 23 => if (c != '-') return false,
        else => if (!std.ascii.isHex(c)) return false,
    };
    return true;
}

const Opening = struct {
    nick: []const u8,
    peer: []const u8,
    id: []const u8,
};

fn openingFor(gpa: Allocator, json: []const u8, dm: ?[]const u8) !?Opening {
    const Status = struct {
        ok: bool = true,
        workspace: struct {
            directories: []const Directory = &.{},
            conversations: []const Conversation,
        },
    };
    const status = try std.json.parseFromSliceLeaky(Status, gpa, json, .{ .ignore_unknown_fields = true });
    if (!status.ok) return null;
    var home: ?Directory = null;
    for (status.workspace.directories) |row| {
        if (!row.home) continue;
        if (home != null or row.id.len == 0) return null;
        home = row;
    }
    const directory = home orelse return null;
    const nick = directory.assignedNick orelse return null;
    if (nick.len == 0) return null;

    var found: ?Opening = null;
    for (status.workspace.conversations) |row| {
        if (row.closed or !std.mem.eql(u8, row.kind, "direct")) continue;
        if (!std.mem.eql(u8, row.directory orelse "", directory.id)) continue;
        if (dm) |id| {
            if (!std.mem.eql(u8, row.id, id)) continue;
        } else if (!std.mem.eql(u8, row.peer orelse "", "bot-admin")) continue;
        if (found != null) return null;
        const intro = row.introduction orelse return null;
        if (!validOpening(intro.opening)) return null;
        // A direct row remembers the introductions it received, oldest
        // first, even when reopened locally. Only the owner may originate
        // this opening. An inbound UUID is controlled by its sender.
        if (dm != null) {
            if (row.openings.len == 0 or !std.mem.eql(u8, row.openings[row.openings.len - 1], intro.opening)) return null;
        } else {
            for (row.openings) |received| if (std.mem.eql(u8, received, intro.opening)) return null;
        }
        found = .{ .nick = nick, .peer = row.peer orelse return null, .id = intro.opening };
    }
    const opening = found orelse return null;
    var matched = false;
    for (status.workspace.conversations) |row| {
        if (row.closed or !std.mem.eql(u8, row.kind, "direct")) continue;
        const intro = row.introduction orelse continue;
        if (!std.mem.eql(u8, intro.opening, opening.id)) continue;
        if (matched) return null;
        matched = true;
    }
    return opening;
}

/// Management starts with an outgoing DM from the deployment's home
/// directory. Directory IDs are scoped to each workspace. Compare the
/// opening and reciprocal registrations across the two snapshots.
pub fn authorizedOpening(gpa: Allocator, owner_json: []const u8, admin_json: []const u8, dm: []const u8) !?[]const u8 {
    if (dm.len == 0) return null;
    const owner = try openingFor(gpa, owner_json, null) orelse return null;
    const admin = try openingFor(gpa, admin_json, dm) orelse return null;
    if (!std.mem.eql(u8, owner.id, admin.id) or !std.mem.eql(u8, owner.nick, admin.peer) or !std.mem.eql(u8, owner.peer, admin.nick)) return null;
    return owner.id;
}

fn authorized(gpa: Allocator, owner_json: []const u8, admin_json: []const u8, dm: []const u8) !bool {
    return try authorizedOpening(gpa, owner_json, admin_json, dm) != null;
}

pub const Action = enum { help, list, history, status, create, role, give, start, stop, restart, remove, restore, delete, confirm, cancel };

pub const Command = struct {
    action: Action,
    name: []const u8 = "",
    role: []const u8 = "",
};

/// A single line carries one verb. Only a role may contain spaces.
pub fn parse(text: []const u8) ?Command {
    if (!std.unicode.utf8ValidateSlice(text)) return null;
    for (text) |c| if (std.ascii.isControl(c)) return null;
    var words = std.mem.tokenizeScalar(u8, text, ' ');
    const word = words.next() orelse return null;
    const action = std.meta.stringToEnum(Action, word) orelse answer(word) orelse return null;
    if (action == .help or action == .list or action == .history or action == .cancel) return if (words.next() == null) .{ .action = action } else null;
    const name = words.next() orelse return null;
    if (action == .confirm) {
        if (name.len != 16) return null;
        for (name) |c| if (!std.ascii.isHex(c)) return null;
    } else if (!members.validName(name)) return null;
    if (action != .give) {
        const extra = words.next() orelse return if (action == .role) null else .{ .action = action, .name = name };
        if ((action != .create and action != .role) or !std.mem.eql(u8, extra, "as")) return null;
    }
    const role = std.mem.trim(u8, words.rest(), " ");
    if (role.len == 0 or role.len > 1024) return null;
    return .{ .action = action, .name = name, .role = role };
}

test "admin inbox processes only the head and ignores files and own replies" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const line =
        \\{"id":9,"event":{"target":{"kind":"direct","id":"inbox"},"notice":{"kind":"line",
        \\"author":"peer","marker":{"id":21,"change":"said"},"text":"create iris as Read \\notes"}},"files":[
    ;
    const page = "{\"pending\":[";
    const received = (try next(gpa, page ++ line ++ "]},{\"id\":10}]}")).?;
    try std.testing.expectEqual(@as(u64, 9), received.id);
    try std.testing.expectEqualStrings("inbox", received.dm);
    try std.testing.expectEqualStrings("create iris as Read \\notes", received.text);
    const ignored = (try next(gpa, page ++ "{\"id\":8}," ++ line ++ "]}]}")).?;
    try std.testing.expectEqual(@as(u64, 8), ignored.id);
    try std.testing.expectEqualStrings("", ignored.dm);
    try std.testing.expectEqualStrings("", (try next(gpa, page ++ line ++ "{}]}]}")).?.dm);
    try std.testing.expectEqualStrings("", (try next(gpa,
        \\{"pending":[{"id":1,"event":{"target":{"kind":"direct","id":"inbox"},"notice":{
        \\"kind":"line","author":"own","marker":{"id":2,"change":"said"},"text":"stop iris"}},"files":[]}]}
    )).?.dm);
    try std.testing.expectEqualStrings("", (try next(gpa,
        \\{"pending":[{"id":1,"event":{"target":{"kind":"direct","id":"inbox"},"notice":{
        \\"kind":"line","author":"peer","marker":{"id":2},"text":"stop iris"}},"files":[]}]}
    )).?.dm);
    try std.testing.expect(try next(gpa, "{\"pending\":[],\"gap\":null}") == null);
    try std.testing.expectError(error.AdminInboxGap, next(gpa, "{\"pending\":[],\"gap\":{}}"));
}

test "management requires an owner-initiated opening on both home registrations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const opening = "1ff942b2-8291-4baa-973b-528b9e546cdc";
    const previous = "4ea70d6e-8530-4cb6-8220-08ecc329c38c";
    const source =
        \\{"workspace":{"directories":[{"id":"local-home","home":true,"assignedNick":"owner"}],"conversations":[
    ;
    const recipient =
        \\{"workspace":{"directories":[{"id":"remote-home","home":true,"assignedNick":"bot-admin"}],"conversations":[
    ;
    const owner_row =
        \\{"kind":"direct","id":"local","peer":"bot-admin","closed":false,
    ;
    const admin_row =
        \\{"kind":"direct","id":"remote","peer":"owner","closed":false,
    ;
    const local = owner_row ++ "\"directory\":\"local-home\",";
    const remote = admin_row ++ "\"directory\":\"remote-home\",";
    const intro = "\"introduction\":{\"opening\":\"" ++ opening ++ "\"}}";
    const received = "\"openings\":[\"" ++ opening ++ "\"],";
    const older = "\"openings\":[\"" ++ previous ++ "\"],";
    const end = "]}}";
    const owner = source ++ local ++ intro ++ end;
    const admin = recipient ++ remote ++ received ++ intro ++ end;
    try std.testing.expect(try authorized(gpa, owner, admin, "remote"));
    const cli_id = "1ff942b282914baa973b528b9e546cdc";
    const cli_intro = "\"introduction\":{\"opening\":\"" ++ cli_id ++ "\"}}";
    const cli_owner = source ++ local ++ cli_intro ++ end;
    const cli_admin = recipient ++ remote ++ "\"openings\":[\"" ++ cli_id ++ "\"]," ++ cli_intro ++ end;
    try std.testing.expectEqualStrings(cli_id, (try authorizedOpening(gpa, cli_owner, cli_admin, "remote")).?);
    // The owner's row keeps its history when it is reopened locally.
    try std.testing.expect(try authorized(gpa, source ++ local ++ older ++ intro ++ end, admin, "remote"));
    try std.testing.expect(!try authorized(gpa, owner, admin, "local"));
    for ([_][]const u8{
        "{\"ok\":false," ++ owner[1..],
        source ++ local ++ received ++ intro ++ end,
        source ++ owner_row ++ "\"directory\":\"foreign\"," ++ intro ++ end,
        source ++ local ++ intro ++ "," ++ local ++ intro ++ end,
        source ++ local ++ "\"introduction\":{\"opening\":\"" ++ previous ++ "\"}}" ++ end,
    }) |wrong_owner| try std.testing.expect(!try authorized(gpa, wrong_owner, admin, "remote"));
    for ([_][]const u8{
        recipient ++ remote ++ intro ++ end,
        recipient ++ remote ++ older ++ intro ++ end,
        recipient ++ admin_row ++ "\"directory\":\"foreign\"," ++ received ++ intro ++ end,
        recipient ++ remote ++ received ++ intro ++ "," ++ local ++ intro ++ end,
        recipient ++ "{\"kind\":\"direct\",\"id\":\"remote\",\"directory\":\"remote-home\",\"peer\":\"other\",\"closed\":false," ++ received ++ intro ++ end,
        recipient ++ "{\"kind\":\"direct\",\"id\":\"remote\",\"directory\":\"remote-home\",\"peer\":\"owner\",\"closed\":true," ++ received ++ intro ++ end,
    }) |wrong_admin| try std.testing.expect(!try authorized(gpa, owner, wrong_admin, "remote"));
}

/// The words that answer a proposal match in any letter case, as `yes` and
/// `no` do, because a phone capitalizes the first word of a line. A verb that
/// names a bot stays exact, so a sentence such as "Stop it" reaches the planner.
fn answer(word: []const u8) ?Action {
    for ([_]Action{ .confirm, .cancel }) |action| if (std.ascii.eqlIgnoreCase(word, @tagName(action))) return action;
    return null;
}

test "admin commands take one bot name and keep the role as data" {
    const create = parse("create iris as Review   Zig patches").?;
    try std.testing.expectEqual(Action.create, create.action);
    try std.testing.expectEqualStrings("iris", create.name);
    try std.testing.expectEqualStrings("Review   Zig patches", create.role);
    try std.testing.expectEqualStrings("f001a002b003c004", parse("confirm f001a002b003c004").?.name);
    try std.testing.expectEqual(Action.confirm, parse("Confirm F001A002B003C004").?.action);
    try std.testing.expectEqual(Action.cancel, parse("Cancel").?.action);
    for ([_][]const u8{ "Delete iris", "Stop it", "Status update", "List" }) |sentence| try std.testing.expect(parse(sentence) == null);
    for ([_][]const u8{ "create iris as", "stop --help", "remove ../bot", "start room", "list all", "restart a b", "confirm bad", "help\nstop iris" }) |bad|
        try std.testing.expect(parse(bad) == null);
}
