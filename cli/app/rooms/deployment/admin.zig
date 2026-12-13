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
const admin = "bot-admin";
const recovery = "Run glowcap apps rooms deployment bots admin on the host with the same --dir and --room flags.";
const busy = "This bot is busy. Wait for its work to finish and try again.";
const unavailable = "I could not verify the bot is idle. Check list before retrying.";
const help = "Send list, create NAME [as ROLE], start NAME, stop NAME, restart NAME, remove NAME or restore NAME. Removal archives the identity and files. Only members enrolled by the host or created here are available.";
// Confirmation belongs to one opening and expires with the process.
// Keep at most one challenge, independent of the per-poll arena.
const Challenge = struct {
    storage: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    pending: ?struct { opening: []const u8, command: policy.Command, code: [16]u8, expires: i96 } = null,

    fn issue(self: *Challenge, io: std.Io, opening: []const u8, cmd: policy.Command, now: i96) ![16]u8 {
        var nonce: [8]u8 = undefined;
        try io.randomSecure(&nonce);
        self.pending = null;
        _ = self.storage.reset(.retain_capacity);
        const gpa = self.storage.allocator();
        const code = std.fmt.bytesToHex(nonce, .lower);
        self.pending = .{ .opening = try gpa.dupe(u8, opening), .command = .{ .action = cmd.action, .name = try gpa.dupe(u8, cmd.name) }, .code = code, .expires = now + 300 * std.time.ns_per_s };
        return code;
    }

    fn consume(self: *Challenge, opening: []const u8, code: []const u8, now: i96) ?policy.Command {
        const saved = self.pending orelse return null;
        if (now >= saved.expires or !eql(u8, saved.opening, opening) or !eql(u8, &saved.code, code)) return null;
        self.pending = null;
        return saved.command;
    }
};

fn child(state: Config, name: []const u8) !Config {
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
        try members.handle(state, docker, admin, .init, &.{}, null, &.{});
        try state.write("bots/" ++ admin ++ "/admin-inbox", "", false);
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

const Inbox = struct {
    state: Config,
    docker: Docker,
    member: Config,

    fn session(self: Inbox, args: []const []const u8) ![]const u8 {
        const project = try members.projectName(self.state, admin);
        const compose = try members.composeFor(self.state, self.member, self.docker, project);
        return compose.session(args, 30);
    }

    fn reply(self: Inbox, dm: []const u8, text: []const u8) !void {
        const gpa = self.state.gpa;
        _ = self.session(&.{ "reply", "--dir=/session-state", try gpa.print("--conversation={s}", .{dm}), try gpa.print("--text={s}", .{text}) }) catch |err| {
            if (err == error.Canceled) return err;
            log.err(self.state.io, "unable to deliver the admin reply ({s})", .{@errorName(err)});
            return error.AdminReplyFailed;
        };
    }

    fn owner(self: Inbox, dm: []const u8) !?[]const u8 {
        const args = try self.docker.composeArgs(&.{ "exec", "-T", "session", "/runtime/bin/glowcap", "apps", "rooms", "session", "status", "--dir=/session-state" });
        const a = try self.docker.sessionResult(args, 15);
        const b = try self.session(&.{ "status", "--dir=/session-state" });
        return policy.authorizedOpening(self.state.gpa, a, b, dm);
    }
};

fn poll(state: Config, docker: Docker, rooms: []const []const u8, challenge: *Challenge) !bool {
    const member = try child(state, admin);
    defer member.dir.close(state.io);
    const inbox: Inbox = .{ .state = state, .docker = docker, .member = member };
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
        const message = if (err == error.Busy)
            "Another deployment operation is in progress. Try again when it finishes."
        else
            "I couldn't confirm completion. Send list before retrying. The host operator can check the deployment log.";
        inbox.reply(req.dm, message) catch |cause| switch (cause) {
            error.AdminReplyFailed => return true,
            else => return cause,
        };
        return true;
    };
}

fn execute(inbox: Inbox, req: policy.Request, rooms: []const []const u8, challenge: *Challenge, opening: []const u8) !bool {
    const state = inbox.state;
    const gpa = state.gpa;
    var cmd = policy.parse(req.text) orelse policy.Command{ .action = .help };
    const now = std.Io.Clock.boot.now(state.io).nanoseconds;
    if (cmd.action == .confirm) {
        cmd = challenge.consume(opening, cmd.name, now) orelse {
            try inbox.reply(req.dm, "No matching confirmation. Repeat the original request.");
            return true;
        };
    } else if (cmd.action == .remove or (cmd.action == .stop and eql(u8, cmd.name, admin))) {
        const code = try challenge.issue(state.io, opening, cmd, now);
        const warning = if (eql(u8, cmd.name, admin)) "I cannot bring myself back after stopping. " ++ recovery else "Removal keeps the identity and files offline.";
        try inbox.reply(req.dm, try gpa.print("{s} {s}? {s} Send confirm {s} within five minutes.", .{ @tagName(cmd.action), cmd.name, warning, code }));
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
    const message = try operate(inbox, req.dm, cmd, rooms);
    try inbox.reply(req.dm, message);
    return true;
}

const Mode = enum { provisioning, managed, archived };
const marker = "admin-access";

fn mode(member: Config) !?Mode {
    const raw = try member.read(marker) orelse return null;
    return std.meta.stringToEnum(Mode, std.mem.trim(u8, raw, " \t\r\n")) orelse error.InvalidAdminAccess;
}

const Health = enum { stopped, busy, idle, unavailable };

fn health(state: Config, docker: Docker, member: Config, name: []const u8) !Health {
    const project = try members.projectName(state, name);
    const compose = try members.composeFor(state, member, docker, project);
    const id = try docker.query(try compose.args(&.{ "ps", "-q", "bot" }));
    if (id.len == 0) return .stopped;
    // tolerant: an unreadable status denies a destructive operation.
    const data = docker.privateQuery(try compose.args(&.{ "exec", "-T", "bot", "/runtime/bin/glowcap", "apps", "rooms", "bot", "status", "--dir=/bot-state" })) catch return .unavailable;
    const Report = struct { running: bool, status: struct { open_turns: u64, sending: u64, queued: u64 } };
    // tolerant: a different status schema cannot establish that the bot is idle.
    const report = std.json.parseFromSliceLeaky(Report, state.gpa, data, .{ .ignore_unknown_fields = true }) catch return .unavailable;
    if (!report.running) return .unavailable;
    const s = report.status;
    return if (s.open_turns != 0 or s.sending != 0 or s.queued != 0) .busy else .idle;
}

fn list(state: Config, docker: Docker) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(state.gpa);
    for (try members.inventory(state, false)) |name| {
        const member = try child(state, name);
        defer member.dir.close(state.io);
        const access = try mode(member) orelse continue;
        const status = if (access == .archived) "archived" else @tagName(try health(state, docker, member, name));
        try out.writer.print("{s} · {s}\n", .{ name, status });
    }
    if (out.written().len == 0) return "No managed bots. Send create NAME [as ROLE] to add one.";
    return out.written();
}

fn operate(inbox: Inbox, dm: []const u8, cmd: policy.Command, rooms: []const []const u8) ![]const u8 {
    const state = inbox.state;
    const docker = inbox.docker;
    const name = cmd.name;
    if (cmd.action == .list) return list(state, docker);
    const path = try state.gpa.print("bots/{s}", .{name});
    const exists = try state.exists(path);
    if (cmd.action == .create) {
        if (exists) return "That name is already reserved. Send list to check your bots.";
        // Only an operator can supply a harness, model or permission. Never
        // copy an existing member's secrets, home or Compose override.
        const template = try state.read("bot-admin.env") orelse return "Creation is disabled. Ask the host operator to install bot-admin.env.";
        if (template.len == 0) return "The host operator must configure bot-admin.env before creating bots.";
        try members.agentDockerfile(state);
        try members.handle(state, docker, name, .init, &.{}, null, &.{});
        const created = try child(state, name);
        defer created.dir.close(state.io);
        try created.write("bot.env", template, true);
        try created.write("instructions/role.md", cmd.role, true);
        // A failed build or partial room admission can be retried with
        // start without silently leaving a new member in DM-only mode.
        try created.write(marker, "provisioning\n", false);
    } else if (!exists) return "Unknown bot. Send list to see managed names.";
    const member = try child(state, name);
    defer member.dir.close(state.io);
    const access = try mode(member) orelse return "This member is outside my management permissions.";
    if (access == .archived and cmd.action != .restore) return "This bot is archived. Use restore NAME.";
    if (access != .archived and cmd.action == .restore) return "Use start for a stopped bot.";
    const current = try health(state, docker, member, name);
    if (current == .unavailable) return unavailable;
    if (cmd.action == .start and current != .stopped) return "This bot is already running. Send list to check its status.";
    if (current == .busy) return busy;
    try inbox.reply(dm, try state.gpa.print("Working on {s} for {s}.", .{ @tagName(cmd.action), name }));
    const starting = cmd.action != .stop and cmd.action != .remove;
    if (starting) {
        try members.agentDockerfile(state);
        try members.buildAgent(state, docker);
    }
    if (cmd.action == .stop or cmd.action == .remove or cmd.action == .restart) {
        // A build can take minutes. Recheck even if no bot was running
        // when the request arrived.
        switch (try health(state, docker, member, name)) {
            .busy => return busy,
            .unavailable => return unavailable,
            .idle, .stopped => {},
        }
        try members.handle(state, docker, name, .down, &.{}, null, &.{});
        if (cmd.action == .remove) {
            try member.write(marker, "archived\n", true);
            return state.gpa.print("Archived {s}. Use restore {s} to recover it.", .{ name, name });
        }
        if (cmd.action == .stop) return state.gpa.print("Stopped {s}.", .{name});
    }
    try members.handle(state, docker, name, .up, if (access == .provisioning) rooms else &.{}, null, &.{});
    if (access != .managed) try member.write(marker, "managed\n", true);
    return state.gpa.print("{s} is running.", .{name});
}

test "a confirmation belongs to one opening and expires at five minutes" {
    var challenge: Challenge = .{};
    defer challenge.storage.deinit();
    const cmd = policy.Command{ .action = .stop, .name = admin };
    const expiry = 300 * std.time.ns_per_s;
    const code = try challenge.issue(std.testing.io, "first", cmd, 0);
    var wrong = code;
    wrong[0] = if (code[0] == '0') '1' else '0';
    try std.testing.expect(challenge.consume("other", &code, 0) == null);
    try std.testing.expect(challenge.consume("first", &wrong, 0) == null);
    const confirmed = challenge.consume("first", &code, expiry - 1).?;
    try std.testing.expectEqual(cmd.action, confirmed.action);
    try std.testing.expectEqualStrings(admin, confirmed.name);
    try std.testing.expect(challenge.consume("first", &code, expiry - 1) == null);
    const second = try challenge.issue(std.testing.io, "second", cmd, 0);
    try std.testing.expect(challenge.consume("second", &second, expiry) == null);
}
