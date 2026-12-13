//! The deployment lock is held for each command. Only explicitly enrolled
//! projects are eligible. Their host settings never enter a reply.
const std = @import("std");
const Config = @import("config.zig").Config;
const Docker = @import("docker.zig").Client;
const admin = @import("admin.zig");
const child = admin.child;
const assignments = @import("admin_assignment.zig");
const members = @import("members.zig");
const policy = @import("admin_policy.zig");
const log = @import("../../../operability/log.zig");
const eql = std.mem.eql;
const busy = "This bot is busy. Wait for its work to finish and try again.";
const unavailable = "I could not verify the bot is idle. Check list before retrying.";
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
    const data = docker.privateQuery(try compose.args(&.{ "exec", "-T", "bot", "/runtime/bin/glowcap", "apps", "rooms", "bot", "status", "--dir=/bot-state" })) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => return err,
        else => return .unavailable,
    };
    const Report = struct { running: bool, status: struct { open_turns: u64, sending: u64, queued: u64 } };
    // tolerant: a different status schema cannot establish that the bot is idle.
    const report = std.json.parseFromSliceLeaky(Report, state.gpa, data, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return .unavailable,
    };
    if (!report.running) return .unavailable;
    const s = report.status;
    return if (s.open_turns != 0 or s.sending != 0 or s.queued != 0) .busy else .idle;
}

pub fn list(state: Config, docker: Docker) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(state.gpa);
    for (try members.inventory(state, false)) |name| {
        const member = try child(state, name);
        defer member.dir.close(state.io);
        const access = try mode(member) orelse continue;
        const status = if (access == .archived) "archived" else @tagName(try health(state, docker, member, name));
        if (out.written().len > 8000) {
            try out.writer.writeAll("More bots are managed here. Send status NAME to check one.");
            break;
        }
        try out.writer.print("{s} · {s}\n", .{ name, status });
    }
    if (out.written().len == 0) return "No managed bots. Send create NAME [as ROLE] to add one.";
    return out.written();
}

fn ready(state: Config, docker: Docker, member: Config, name: []const u8) !bool {
    const compose = try members.composeFor(state, member, docker, try members.projectName(state, name));
    _ = docker.privateQuery(try compose.args(&.{ "exec", "-T", "bot", "/runtime/bin/glowcap", "apps", "rooms", "bot", "ready", "--dir=/bot-state" })) catch |err| switch (err) {
        error.DockerCommandFailed, error.DockerTimedOut => return false,
        else => return err,
    };
    return true;
}

fn location(state: Config, docker: Docker, member: Config, name: []const u8) ![]const u8 {
    const compose = try members.composeFor(state, member, docker, try members.projectName(state, name));
    const data = try compose.session(&.{ "status", "--dir=/session-state" }, 15);
    const Room = struct { kind: []const u8, name: ?[]const u8 = null, seat: ?[]const u8 = null };
    const Status = struct { ok: bool, workspace: struct { conversations: []const Room } };
    const result = try std.json.parseFromSliceLeaky(Status, state.gpa, data, .{ .ignore_unknown_fields = true });
    if (!result.ok) return error.MemberSessionCommandFailed;
    var out: std.Io.Writer.Allocating = .init(state.gpa);
    for (result.workspace.conversations) |item| {
        if (!eql(u8, item.kind, "room") or item.seat == null or item.seat.?.len == 0) continue;
        const room = item.name orelse continue;
        if (room.len == 0 or room.len > 128 or std.mem.findScalar(u8, room, 0) != null) continue;
        if (out.written().len > 1500) {
            try out.writer.writeAll(" and more");
            break;
        }
        try out.writer.print("{s}#{s}", .{ if (out.written().len == 0) "Joined " else ", ", room });
    }
    return if (out.written().len == 0) "No joined rooms." else out.written();
}

fn describe(state: Config, docker: Docker, member: Config, name: []const u8, access: Mode) ![]const u8 {
    const current = if (access == .archived) Health.stopped else try health(state, docker, member, name);
    const running = current == .busy or current == .idle;
    const label = if (access == .archived) "archived" else @tagName(current);
    const availability: []const u8 = if (!running) "" else if (try ready(state, docker, member, name)) " · ready" else " · not ready";
    const rooms = if (running) location(state, docker, member, name) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => return err,
        else => "I couldn't check room memberships.",
    } else "";
    const saved = try assignments.load(member);
    const text = if (saved) |assignment| assignment.visible else "";
    // Leave space for the room names and heading within a Rooms line.
    var end = @min(text.len, 6000);
    while (end < text.len and text[end] & 0xc0 == 0x80) end -= 1;
    const brief = if (text.len == 0) "No assignment recorded in this inbox." else text[0..end];
    return state.gpa.print("{s} · {s}{s}\n{s}{s}{s}{s}", .{
        name,  label,                            availability,
        rooms, if (rooms.len == 0) "" else "\n", brief,
        if (end < text.len) "…" else "",
    });
}

fn duplicate(state: Config, role: []const u8) !?[]const u8 {
    if (role.len == 0) return null;
    for (try members.inventory(state, false)) |name| {
        const member = try child(state, name);
        defer member.dir.close(state.io);
        if ((try mode(member) orelse continue) == .archived) continue;
        const saved = try assignments.load(member) orelse continue;
        var lines = std.mem.splitScalar(u8, saved.visible, '\n');
        if (std.ascii.eqlIgnoreCase(lines.first(), role)) return name;
    }
    return null;
}

fn receipt(state: Config, docker: Docker, member: Config, name: []const u8, prefix: []const u8) ![]const u8 {
    if (try ready(state, docker, member, name)) return state.gpa.print("{s}{s} is ready. Open /msg {s} to start a conversation.", .{ prefix, name, name });
    return state.gpa.print("{s}I couldn't confirm that {s} is ready. Send status {s} to check again.", .{ prefix, name, name });
}

fn edit(inbox: admin.Inbox, dm: []const u8, cmd: policy.Command, member: Config, current: Health, access: Mode) ![]const u8 {
    const state = inbox.state;
    const docker = inbox.docker;
    const name = cmd.name;
    const old = try assignments.load(member) orelse return "Ask the host operator to check the role file and its permissions.";
    const next = try old.change(state.gpa, cmd) orelse return state.gpa.print("{s} already has those instructions.", .{name});
    if (next.instructions.len > assignments.limit) return "Those instructions exceed 16 KiB. Replace the role with a shorter one.";
    const message = try state.gpa.print("{s} {s}. ", .{ if (cmd.action == .give) "Added instructions for" else "Updated", name });
    const restart = current == .idle;
    if (restart) try inbox.reply(dm, try state.gpa.print("I’ll restart {s} to apply the instructions.", .{name}));
    const compose = try members.composeFor(state, member, docker, try members.projectName(state, name));
    if (try health(state, docker, member, name) != current) return "The bot's status changed. Check its status and try again.";
    const changed = "The host changed this bot's settings. Check its status and try again.";
    if (try mode(member) != access) return changed;
    const latest = try assignments.load(member) orelse return changed;
    if (!eql(u8, latest.instructions, old.instructions)) return changed;
    // Only the agent restarts. Keep the member session, image and grants.
    if (restart) try docker.run(try compose.args(&.{ "stop", "bot" }), 120);
    next.save(member) catch |err| {
        if (err == error.Canceled) return err;
        log.err(state.io, "could not save {s}'s assignment ({s})", .{ name, @errorName(err) });
        return state.gpa.print("I couldn't confirm the update. {s} is stopped. Ask the host operator to check the role file before sending start {s}.", .{ name, name });
    };
    if (!restart) return state.gpa.print("{s}The bot is still stopped. Send start {s} when you're ready.", .{ message, name });
    docker.run(try compose.args(&.{ "up", "-d", "--no-recreate", "--no-deps", "--wait", "--wait-timeout", "120", "bot" }), 150) catch |err| switch (err) {
        error.DockerCommandFailed, error.DockerTimedOut => return state.gpa.print("{s}I couldn't confirm the restart. Send status {s}.", .{ message, name }),
        else => return err,
    };
    return receipt(state, docker, member, name, message);
}

pub fn operate(inbox: admin.Inbox, dm: []const u8, cmd: policy.Command, rooms: []const []const u8) ![]const u8 {
    const state = inbox.state;
    const docker = inbox.docker;
    const name = cmd.name;
    switch (cmd.action) {
        .list => return list(state, docker),
        .help, .history, .confirm, .cancel => return error.InvalidAdminAction,
        .status, .create, .start, .stop, .restart, .remove, .restore, .role, .give => {},
    }
    const path = try state.gpa.print("bots/{s}", .{name});
    const exists = try state.exists(path);
    if (cmd.action == .create) {
        if (exists) return "That name is already reserved. Send list to check your bots.";
        if (try duplicate(state, cmd.role)) |other| return state.gpa.print(
            "{s} already has that assignment. To add a second bot, send create {s} without a role, then role {s} as ROLE.",
            .{ other, name, name },
        );
        // Only an operator can supply a harness, model or permission. Never
        // copy an existing member's secrets, home or Compose override.
        const template = try state.read("bot-admin.env") orelse return "Creation is disabled. Ask the host operator to install bot-admin.env.";
        if (template.len == 0) return "The host operator must configure bot-admin.env before creating bots.";
        try members.agentDockerfile(state);
        try members.handle(state, docker, name, .init, &.{}, null, &.{});
        const created = try child(state, name);
        defer created.dir.close(state.io);
        try created.write("bot.env", template, true);
        try assignments.Assignment.replace(cmd.role).save(created);
        // A failed build or partial room admission can be retried with
        // start without silently leaving a new member in DM-only mode.
        try created.write(marker, "provisioning\n", false);
    } else if (!exists) return "Unknown bot. Send list to see managed names.";
    const member = try child(state, name);
    defer member.dir.close(state.io);
    const access = try mode(member) orelse return "This member is outside my management permissions.";
    if (cmd.action == .status) return describe(state, docker, member, name, access);
    if (access == .archived and cmd.action != .restore) return state.gpa.print("{s} is archived. Send restore {s} to bring it back.", .{ name, name });
    if (access != .archived and cmd.action == .restore) return "Use start for a stopped bot.";
    const current = try health(state, docker, member, name);
    if (current == .unavailable) return unavailable;
    if (cmd.action == .start and current != .stopped) return receipt(state, docker, member, name, "");
    if (cmd.action == .restore and current != .stopped) return "This archived bot is running. Ask the host operator to check its state.";
    if (current == .busy) return busy;
    if (cmd.action == .role or cmd.action == .give) return edit(inbox, dm, cmd, member, current, access);
    const progress: []const u8 = switch (cmd.action) {
        .create, .start => "Starting",
        .stop => "Stopping",
        .restart => "Restarting",
        .remove => "Archiving",
        .restore => "Restoring",
        else => unreachable,
    };
    try inbox.reply(dm, try state.gpa.print("{s} {s}…", .{ progress, name }));
    const starting = cmd.action != .stop and cmd.action != .remove;
    if (starting) {
        try members.agentDockerfile(state);
        try members.buildAgent(state, docker);
    }
    // Recheck after the potentially long image build. The host can
    // withdraw access, or the bot can take a turn, while we wait.
    if (try mode(member) != access) return "The host changed this bot's management permissions. Send list to check.";
    switch (try health(state, docker, member, name)) {
        .busy => return busy,
        .unavailable => return unavailable,
        .idle => if (current == .stopped) return "This bot just started. Send list to check its status.",
        .stopped => {},
    }
    if (cmd.action == .stop or cmd.action == .remove or cmd.action == .restart) {
        try members.handle(state, docker, name, .down, &.{}, null, &.{});
        if (cmd.action == .remove) {
            try member.write(marker, "archived\n", true);
            return state.gpa.print("Archived {s}. Use restore {s} to recover it.", .{ name, name });
        }
        if (cmd.action == .stop) return state.gpa.print("Stopped {s}.", .{name});
    }
    members.handle(state, docker, name, .up, if (access == .provisioning) rooms else &.{}, null, &.{}) catch |err| switch (err) {
        error.DockerTimedOut, error.DockerCommandFailed, error.MemberSessionCommandFailed => {
            const retry: []const u8 = if (access == .archived) "restore" else "start";
            return state.gpa.print("I couldn't confirm that {s} started. Send status {s} to check. If it’s stopped, retry with {s} {s}.", .{ name, name, retry, name });
        },
        else => return err,
    };
    if (access != .managed) try member.write(marker, "managed\n", true);
    return receipt(state, docker, member, name, "");
}
