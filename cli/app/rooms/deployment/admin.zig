//! A foreground deployment operator. Only the dedicated member sees the
//! inbox. No bot or language model receives a Docker or operator capability.
const std = @import("std");
const Config = @import("config.zig").Config;
const Docker = @import("docker.zig").Client;
const members = @import("members.zig");
const policy = @import("admin_policy.zig");
const locks = @import("../../../operability/state_lock.zig");
const log = @import("../../../operability/log.zig");
const eql = std.mem.eql;
pub const admin = "bot-admin";
const recovery = "Run glowcap apps rooms deployment bots admin on the host with the same --dir and --room flags.";
const operations = @import("admin_operations.zig");
const erase = @import("admin_erase.zig");
const deletion = @import("admin_delete.zig");
const planner = @import("admin_planner.zig");
const help = "I manage this deployment’s bots. Send list to see them, status NAME to check one or history for recent results. I can create NAME as ROLE, give NAME NOTE, replace a role with role NAME as ROLE, start, stop, restart, remove or restore a bot. Removal archives the bot. For permanent deletion use delete NAME and confirm with the code I send. Start each command with a lowercase word.";
// Confirmation belongs to one opening and expires with the process.
// Keep at most one challenge, independent of the per-poll arena.
const Challenge = struct {
    history: @import("admin_history.zig").History = .{},
    storage: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    pending: ?struct { opening: []const u8, command: policy.Command, project: ?[]const u8, code: ?[16]u8, expires: i96, through: u64 } = null,

    fn issue(self: *Challenge, opening: []const u8, cmd: policy.Command, now: i96, through: u64, code: ?[16]u8, project: ?[]const u8) !void {
        self.pending = null;
        _ = self.storage.reset(.retain_capacity);
        const gpa = self.storage.allocator();
        self.pending = .{ .opening = try gpa.dupe(u8, opening), .command = .{ .action = cmd.action, .name = try gpa.dupe(u8, cmd.name), .role = try gpa.dupe(u8, cmd.role) }, .through = through, .code = code, .project = if (project) |id| try gpa.dupe(u8, id) else null, .expires = now + 300 * std.time.ns_per_s };
    }

    // Only a later turn in the same opening can answer. A pre-existing
    // queued reply cannot answer a question the owner has not seen yet.
    fn take(self: *Challenge, opening: []const u8, id: u64, now: i96) @TypeOf(self.pending) {
        const saved = self.pending orelse return null;
        if (id <= saved.through) return null;
        self.pending = null;
        if (now >= saved.expires or !eql(u8, saved.opening, opening)) return null;
        return saved;
    }
};

pub fn child(state: Config, name: []const u8) !Config {
    const path = try std.Io.Dir.path.join(state.gpa, &.{ "bots", name });
    return .{
        .dir = try state.dir.openDir(state.io, path, .{ .follow_symlinks = false }),
        .io = state.io,
        .gpa = state.gpa,
        .path = try std.Io.Dir.path.join(state.gpa, &.{ state.path, path }),
        .templates = state.templates,
    };
}

fn setup(state: Config, docker: Docker, rooms: []const []const u8) !void {
    var guard = try locks.tryAcquire(state.io, state.path);
    defer guard.deinit();
    if (!try state.exists("bots/" ++ admin)) {
        try members.agentDockerfile(state);
        try operations.enroll(state, admin, null, "");
    }
    if (!try state.exists("bots/" ++ admin ++ "/admin-inbox")) {
        log.err(state.io, "bot-admin already belongs to another member. Choose a deployment with a free bot-admin name", .{});
        return error.AdminNameTaken;
    }
    try members.handle(state, docker, admin, .init, rooms, null, &.{});
}

pub fn serve(state: Config, docker: Docker, rooms: []const []const u8) !void {
    for (rooms) |room| if (room.len == 0) return error.EmptyRoomName;
    var lease = try locks.tryAcquire(state.io, try std.Io.Dir.path.join(state.gpa, &.{ state.path, "admin" }));
    defer lease.deinit();
    try setup(state, docker, rooms);
    log.writeMsg(state.io, "From the deployment’s shared session, open /msg bot-admin and send help. Keep this process running to answer requests.\n");
    var challenge: Challenge = .{};
    defer challenge.storage.deinit();
    while (true) {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        var current = state;
        var client = docker;
        current.gpa = arena.allocator();
        client.gpa = arena.allocator();
        if (!try poll(current, client, rooms, &challenge)) break;
    }
}

pub const Inbox = struct {
    state: Config,
    docker: Docker,
    member: Config,
    history: *@import("admin_history.zig").History,

    fn session(self: Inbox, args: []const []const u8) ![]const u8 {
        const project = try members.projectName(self.state, admin);
        const compose = try members.composeFor(self.state, self.member, self.docker, project);
        return compose.session(args, 30);
    }

    pub fn reply(self: Inbox, dm: []const u8, text: []const u8) !void {
        const gpa = self.state.gpa;
        _ = self.session(&.{ "reply", "--dir=/session-state", try gpa.print("--conversation={s}", .{dm}), try gpa.print("--text={s}", .{text}) }) catch |err| {
            if (err == error.Canceled) return err;
            log.err(self.state.io, "unable to deliver the admin reply ({s})", .{@errorName(err)});
            return error.AdminReplyFailed;
        };
    }

    pub fn owner(self: Inbox, dm: []const u8) !?[]const u8 {
        const args = try self.docker.composeArgs(&.{ "exec", "-T", "session", "/runtime/bin/glowcap", "apps", "rooms", "session", "status", "--dir=/session-state" });
        const a = try self.docker.sessionResult(args, 15);
        const b = try self.session(&.{ "status", "--dir=/session-state" });
        return policy.authorizedOpening(self.state.gpa, a, b, dm);
    }
};

fn poll(state: Config, docker: Docker, rooms: []const []const u8, challenge: *Challenge) !bool {
    const member = try child(state, admin);
    defer member.dir.close(state.io);
    const inbox: Inbox = .{ .state = state, .docker = docker, .member = member, .history = &challenge.history };
    const json = try inbox.session(&.{ "tick", "--dir=/session-state", "--wait=10" });
    const next = policy.next(state.gpa, json) catch |err| {
        if (err == error.AdminInboxGap) log.err(state.io, "Some events were not retained. Inspect deployment bots session bot-admin -- status. To accept that loss, run deployment bots session bot-admin -- resume --accept-gap and restart the controller", .{});
        return err;
    };
    const req = next orelse return true;
    const verified = if (req.dm.len == 0) null else try inbox.owner(req.dm);
    // Consume before acting. A restart after an uncertain Docker result
    // must never replay a mutation from the session's durable inbox.
    const receipt = try inbox.session(&.{ "dismiss", "--dir=/session-state", try state.gpa.print("--id={d}", .{req.id}) });
    const Receipt = struct { ok: bool, acknowledged: u64 };
    const result = try std.json.parseFromSliceLeaky(Receipt, state.gpa, receipt, .{ .ignore_unknown_fields = true });
    if (!result.ok or result.acknowledged > 1) return error.InvalidDismissal;
    if (result.acknowledged == 0) return true; // Another operator already dismissed it.
    const opening = verified orelse return true;
    return execute(inbox, req, rooms, challenge, opening) catch |err| {
        if (err == error.Canceled) return err;
        // Never replay a dismissed command or retry a reply to a closed DM.
        if (err == error.AdminReplyFailed) return true;
        log.err(state.io, "admin request {d} failed ({s})", .{ req.id, @errorName(err) });
        // The lock is taken before any effect, and an approval is spent by then.
        const message = if (err == error.Busy)
            "Another deployment operation is in progress, so nothing changed. When it finishes, send the request again from the start."
        else
            "I couldn't confirm completion. Send list before retrying. The host operator can check the deployment log.";
        inbox.reply(req.dm, message) catch |cause| switch (cause) {
            error.AdminReplyFailed => return true,
            else => return cause,
        };
        return true;
    };
}

fn affirmative(text: []const u8) bool {
    const answer = std.mem.trim(u8, text, " .!");
    for ([_][]const u8{ "yes", "yes please", "yes, please", "yes, go ahead", "yes go ahead", "go ahead", "ok do it", "ok, do it", "okay do it", "do it" }) |word| {
        if (std.ascii.eqlIgnoreCase(answer, word)) return true;
    }
    return false;
}

fn propose(inbox: Inbox, req: policy.Request, challenge: *Challenge, opening: []const u8, cmd: policy.Command, coded: bool) !void {
    const state = inbox.state;
    const gpa = state.gpa;
    const self_stop = eql(u8, cmd.name, admin) and (cmd.action == .stop or cmd.action == .remove);
    var project: ?[]const u8 = null;
    if (cmd.action == .delete and eql(u8, cmd.name, admin)) return inbox.reply(req.dm, "I can’t delete myself. Send stop " ++ admin ++ " to stop me.");
    if (!self_stop and cmd.action != .create) {
        const item = try operations.target(state, cmd.name) orelse return inbox.reply(req.dm, "I can’t verify that managed bot. Send list to check its name and permissions.");
        if (item.staged and cmd.action != .delete) return inbox.reply(req.dm, try erase.incomplete(state, cmd.name));
        if (cmd.action == .delete) switch (item.deletion) {
            .granted => {},
            .unreadable => {
                deletion.logUnreadable(state, cmd.name);
                return inbox.reply(req.dm, try operations.unreadableWords(gpa, item, cmd.name));
            },
            .not_granted => |withheld| {
                log.err(state.io, "refused to delete {s}: {s}{s}{s}", .{ cmd.name, withheld.reason.found(), if (withheld.entry.len == 0) "" else ": ", withheld.entry });
                const requires = "Permanent deletion requires " ++ deletion.requires ++ ", which the host operator sets up. ";
                return inbox.reply(req.dm, if (item.access == .archived) requires ++ "This bot stays archived." else try gpa.print(requires ++ "Send remove {s} to archive it instead.", .{cmd.name}));
            },
        };
        project = item.project;
    }
    const note: []const u8 = if (self_stop) "I cannot bring myself back after stopping. " ++ recovery else switch (cmd.action) {
        .remove => "I’ll archive the bot so you can restore its identity and files.",
        .delete => "This permanently removes its identity, session, agent memory and local files. I can’t restore them. Backups and messages held by others stay.",
        .role => "This replaces the current instructions and restarts a running bot.",
        .give => "This adds to the current instructions and restarts a running bot.",
        else => "",
    };
    const code = if (coded or cmd.action == .delete) blk: {
        var nonce: [8]u8 = undefined;
        try state.io.randomSecure(&nonce);
        break :blk std.fmt.bytesToHex(nonce, .lower);
    } else null;
    try challenge.issue(opening, cmd, std.Io.Clock.boot.now(state.io).nanoseconds, req.id, code, project);
    errdefer challenge.pending = null;
    const question: []const u8 = if (cmd.action == .delete)
        try gpa.print("Send confirm {s} within five minutes to delete permanently, or cancel. A simple yes won’t delete anything.", .{code.?})
    else if (code) |value|
        try gpa.print("Send confirm {s} within five minutes, or reply yes or cancel.", .{value})
    else
        "Should I go ahead? Reply with just yes or cancel within five minutes.";
    const title: []const u8 = switch (cmd.action) {
        .role => "I can replace the instructions for",
        .give => "I can add instructions for",
        else => try gpa.print("I can {s}", .{@tagName(cmd.action)}),
    };
    const role = if (cmd.role.len != 0) try gpa.print("\n\n{s}", .{cmd.role}) else "";
    try deliver(inbox, req, challenge, try gpa.print("{s} {s}.{s}{s}{s}\n\n{s}", .{ title, cmd.name, if (note.len > 0) @as([]const u8, " ") else "", note, role, question }));
}

// A clarification is a fresh delivery of the same offer. Keep the original
// expiry and require the owner's next answer to follow this message.
fn deliver(inbox: Inbox, req: policy.Request, challenge: *Challenge, message: []const u8) !void {
    errdefer challenge.pending = null;
    try inbox.reply(req.dm, message);
    const gpa = inbox.state.gpa;
    const page = try inbox.session(&.{ "tick", "--dir=/session-state", "--wait=0" });
    const Page = struct { ok: bool, gap: ?std.json.Value = null, pending: []const struct { id: u64 }, more: bool };
    const seen = try std.json.parseFromSliceLeaky(Page, gpa, page, .{ .ignore_unknown_fields = true });
    if (!seen.ok or seen.more or seen.gap != null) return error.AdminInboxGap;
    for (seen.pending) |row| challenge.pending.?.through = @max(challenge.pending.?.through, row.id);
}

fn execute(inbox: Inbox, req: policy.Request, rooms: []const []const u8, challenge: *Challenge, opening: []const u8) !bool {
    const state = inbox.state;
    challenge.history.select(opening);
    const parsed = policy.parse(req.text);
    var cmd = parsed orelse policy.Command{ .action = .help };
    const approving = cmd.action == .confirm or affirmative(req.text);
    const previous = challenge.take(opening, req.id, std.Io.Clock.boot.now(state.io).nanoseconds);
    if (!approving) challenge.pending = null;
    if (parsed == null) {
        var words = std.mem.tokenizeAny(u8, req.text, " \t\r\n");
        if (std.ascii.eqlIgnoreCase(words.next() orelse "", "confirm")) {
            try inbox.reply(req.dm, "No matching confirmation. Repeat the original request.");
            return true;
        }
    }
    if (approving) {
        if (previous == null or (cmd.action == .confirm and (previous.?.code == null or !std.ascii.eqlIgnoreCase(&previous.?.code.?, cmd.name)))) {
            try inbox.reply(req.dm, "No matching confirmation. Repeat the original request.");
            return true;
        }
        if (previous.?.command.action == .delete and cmd.action != .confirm) {
            try inbox.reply(req.dm, "Deletion requires the exact confirmation code. Nothing changed. Ask again for a fresh code.");
            return true;
        }
        cmd = previous.?.command;
    } else if (cmd.action == .cancel or std.ascii.eqlIgnoreCase(req.text, "no")) {
        try inbox.reply(req.dm, if (previous != null) "Cancelled. Nothing changed." else "There’s no pending change.");
        return true;
    } else if (cmd.action == .history) {
        try inbox.reply(req.dm, try challenge.history.report(state.gpa));
        return true;
    } else if (parsed == null) {
        const target = challenge.history.last();
        if (std.ascii.eqlIgnoreCase(req.text, "tear it down") or std.ascii.eqlIgnoreCase(req.text, "take it down")) {
            if (target) |name| {
                try propose(inbox, req, challenge, opening, .{ .action = .remove, .name = name }, false);
            } else try inbox.reply(req.dm, "Which bot should I remove?");
            return true;
        }
        const prior = if (previous) |saved| saved.command else null;
        const plan = planner.ask(inbox, req, opening, prior, target) catch |err| {
            if (err == error.Canceled) return err;
            if (err == error.AdminReplyFailed) return true;
            try inbox.reply(req.dm, "I couldn’t make a plan. Nothing changed. Send help for direct commands.");
            return true;
        };
        if (previous) |saved| {
            const pending = saved.command;
            const explanation = if (plan) |result| switch (result) {
                .say => |answer| answer,
                .proposal => |proposal| blk: {
                    if (proposal.action != pending.action or !eql(u8, proposal.name, pending.name) or !eql(u8, proposal.role, pending.role)) {
                        try propose(inbox, req, challenge, opening, proposal, false);
                        return true;
                    }
                    break :blk null;
                },
            } else null;
            if (std.Io.Clock.boot.now(state.io).nanoseconds >= saved.expires) {
                try inbox.reply(req.dm, "That proposal expired. Nothing changed. Ask me again to start over.");
                return true;
            }
            const why = explanation orelse if (pending.action == .remove)
                "Archiving keeps the bot’s identity and files. To permanently erase them, ask for deletion separately."
            else
                "I haven’t made a change. Send any new instructions separately from your approval.";
            const verb = if (pending.action == .remove) "archive" else @tagName(pending.action);
            const instructions = if (pending.action == .delete)
                try state.gpa.print("Use confirm {s} to delete permanently, or cancel. The original deadline still applies.", .{saved.code.?})
            else
                "Reply with just yes to proceed or cancel to leave it as it is.";
            const message = try state.gpa.print("{s}\n\nStill pending: {s} {s}. {s}", .{ why, verb, pending.name, instructions });
            challenge.pending = saved;
            try deliver(inbox, req, challenge, message);
            return true;
        }
        if (plan) |result| {
            switch (result) {
                .say => |answer| try inbox.reply(req.dm, answer),
                .proposal => |proposal| try propose(inbox, req, challenge, opening, proposal, false),
            }
            return true;
        }
    } else if (cmd.action == .delete or cmd.action == .remove or (cmd.action == .stop and eql(u8, cmd.name, admin)) or cmd.action == .role or cmd.action == .give) {
        try propose(inbox, req, challenge, opening, cmd, cmd.action == .remove or cmd.action == .stop);
        return true;
    }
    if (cmd.action == .help) {
        try inbox.reply(req.dm, help);
        return true;
    }
    var guard = try locks.tryAcquire(state.io, state.path);
    defer guard.deinit();
    if (eql(u8, cmd.name, admin)) {
        if (cmd.action != .stop and cmd.action != .remove) {
            try inbox.reply(req.dm, "The host runs this inbox. Use stop bot-admin to end management.");
            return true;
        }
        try inbox.reply(req.dm, "Stopping. " ++ recovery);
        try members.handle(state, inbox.docker, admin, .down, &.{}, null, &.{});
        return false;
    }
    const selected = try state.image();
    if (selected == null or !eql(u8, selected.?, inbox.docker.environ.get("GLOWCAP_ROOMS_IMAGE") orelse "")) {
        const changed = "The deployment image changed. Management has stopped. " ++ recovery;
        log.writeMsg(state.io, changed ++ "\n");
        inbox.reply(req.dm, changed) catch |err| switch (err) {
            error.AdminReplyFailed => {},
            else => return err,
        };
        return false;
    }
    const project = if (approving) previous.?.project else null;
    if (project) |id| {
        const current = try operations.target(state, cmd.name);
        // `erase` answers a deletion's own changes with their cause.
        if (cmd.action != .delete and (current == null or (!current.?.twin and !eql(u8, id, current.?.project)))) {
            try inbox.reply(req.dm, "This bot or its enrollment changed. Nothing changed on my end. Send list to check.");
            return true;
        }
    }
    const message = if (cmd.action == .delete)
        try erase.erase(inbox, req.dm, cmd.name, project orelse return error.InvalidAdminAction)
    else
        try operations.operate(inbox, req.dm, cmd, rooms);
    if (cmd.action != .list and cmd.action != .status) challenge.history.remember(cmd, message);
    try inbox.reply(req.dm, message);
    return true;
}

test "the proposal owns its role and only a later request in the same opening can consume it" {
    var challenge: Challenge = .{};
    defer challenge.storage.deinit();
    var role = "Review code".*;
    const cmd = policy.Command{ .action = .create, .name = "iris", .role = &role };
    const expiry = 300 * std.time.ns_per_s;
    for ([_]u64{ 1, 2, 100 }) |through| {
        role = "Review code".*;
        try challenge.issue("first", cmd, 0, through, null, null);
        role[0] = 'X';
        try std.testing.expect(challenge.take("first", through, 0) == null);
        const agreed = challenge.take("first", through + 1, expiry - 1).?;
        try std.testing.expectEqualStrings("Review code", agreed.command.role);
        try std.testing.expect(challenge.take("first", through + 2, expiry - 1) == null);
        try challenge.issue("first", cmd, 0, through, null, null);
        try std.testing.expect(challenge.take("other", through + 1, 1) == null);
        try challenge.issue("first", cmd, 0, through, null, null);
        try std.testing.expect(challenge.take("first", through + 1, expiry) == null);
    }
}
