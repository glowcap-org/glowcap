//! The deployment lock is held for each command. Only explicitly enrolled
//! projects are eligible. Their host settings never enter a reply.
const std = @import("std");
const Config = @import("config.zig").Config;
const Docker = @import("docker.zig").Client;
const admin = @import("admin.zig");
const child = admin.child;
const deletion = @import("admin_delete.zig");
const assignments = @import("admin_assignment.zig");
const members = @import("members.zig");
const policy = @import("admin_policy.zig");
const log = @import("../../../operability/log.zig");
const eql = std.mem.eql;
const busy = "This bot is busy. Wait for its work to finish and try again.";
const unavailable = "I could not verify the bot is idle. Check list before retrying.";
const unknown = "Unknown bot. Send list to see managed names.";
pub const Mode = enum { provisioning, managed, archived };
pub const marker = "admin-access";
pub const phase = "admin-state";
pub const unreadable = "I couldn't read this bot's files, so I can't confirm it uses standard private storage. Nothing changed. Ask the host operator to check their permissions.";
/// What `delete` answers when the controller cannot read what finishes or
/// permits the deletion. A retired directory names the host remedy.
pub fn unreadableWords(gpa: std.mem.Allocator, item: Target, name: []const u8) ![]const u8 {
    if (!item.staged) return unreadable;
    if (item.twin) return twinWords(gpa, name);
    return gpa.print("I can't read the project recorded for {s}'s unfinished deletion, so I can't finish it. {s}", .{ name, try finishWords(gpa, item, name) });
}

/// The one remedy for a retired name: `delete` finishes it, unless the
/// controller cannot read the retired record or a live directory of the same
/// name exists, which only the host can settle.
pub fn finishWords(gpa: std.mem.Allocator, item: Target, name: []const u8) ![]const u8 {
    if (item.twin) return twinWords(gpa, name);
    if (item.deletion == .unreadable) return gpa.print("The host operator can {s}", .{members.delete_on_host});
    return sendDelete(gpa, name);
}

fn sendDelete(gpa: std.mem.Allocator, name: []const u8) ![]const u8 {
    return gpa.print("Send delete {s} to finish it.", .{name});
}

/// A bot directory and a retired directory of one name: removing either one's
/// volumes could destroy the other's data, so the controller removes nothing
/// while both exist.
fn twinWords(gpa: std.mem.Allocator, name: []const u8) ![]const u8 {
    return gpa.print("A bot directory named {s} exists beside its unfinished deletion. I remove nothing while both exist. The host operator must finish or remove one of them, and can {s}", .{ name, members.delete_on_host });
}

const withdrawn = "The host changed this bot's management permissions. Send list to check.";

fn mode(member: Config) !?Mode {
    const raw = try member.read(marker) orelse return null;
    // Older inboxes recorded the phase in the enrollment file. Never
    // rewrite that file: the host can withdraw access even during a build.
    const initial = statusValue(raw) orelse return invalid(member);
    const stored = try member.read(phase) orelse return initial;
    return statusValue(stored) orelse invalid(member);
}

fn statusValue(raw: []const u8) ?Mode {
    return std.meta.stringToEnum(Mode, std.mem.trim(u8, raw, " \t\r\n"));
}

fn invalid(member: Config) ?Mode {
    log.err(member.io, "check admin-access and admin-state in {s}. Skipping this enrollment", .{member.path});
    return null;
}

fn setPhase(member: Config, value: Mode) !void {
    try member.write(phase, @tagName(value), true);
    try member.syncDirectory(".");
}

/// Publish only a fully prepared identity. A failed or interrupted write
/// cannot reserve the requested name or claim a preexisting member.
pub fn enroll(state: Config, name: []const u8, settings: ?[]const u8, role: []const u8) !void {
    const root = try state.dir.createDirPathOpen(state.io, "bots", .{ .permissions = .fromMode(0o700) });
    defer root.close(state.io);
    var nonce: [12]u8 = undefined;
    try state.io.randomSecure(&nonce);
    const stage = try state.gpa.print(".prepare-{s}", .{std.fmt.bytesToHex(nonce, .lower)});
    try root.createDir(state.io, stage, .fromMode(0o700));
    errdefer root.deleteTree(state.io, stage) catch |err| log.err(state.io, "could not clear {s} ({s})", .{ stage, @errorName(err) });
    const member = try child(state, stage);
    defer member.dir.close(state.io);
    try members.prepare(member);
    if (settings) |template| {
        try member.write("bot.env", template, true);
        try assignments.Assignment.replace(role).save(member);
        try member.write(phase, "provisioning", false);
        try deletion.allow(member);
        try member.write(marker, "managed\n", false);
    } else try member.write("admin-inbox", "", false);
    try member.syncDirectory(".");
    try root.renamePreserve(stage, root, name, state.io);
    try state.syncDirectory("bots");
    try state.syncDirectory(".");
}

const Health = enum { stopped, busy, idle, unavailable };

fn health(state: Config, docker: Docker, member: Config, name: []const u8) !Health {
    // tolerant: a failed probe blocks changes to this bot without hiding its peers.
    return probe(state, docker, member, name) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => return err,
        else => {
            log.err(state.io, "could not verify {s}'s status ({s})", .{ name, @errorName(err) });
            return .unavailable;
        },
    };
}

fn probe(state: Config, docker: Docker, member: Config, name: []const u8) !Health {
    const project = try members.projectName(state, name);
    const compose = try members.composeFor(state, member, docker, project);
    const id = try docker.query(try compose.args(&.{ "ps", "-q", "bot" }));
    if (id.len == 0) return .stopped;
    const data = try docker.privateQuery(try compose.args(&.{ "exec", "-T", "bot", "/runtime/bin/glowcap", "apps", "rooms", "bot", "status", "--dir=/bot-state" }));
    const Report = struct { running: bool, status: struct { open_turns: u64, sending: u64, queued: u64 } };
    const report = try std.json.parseFromSliceLeaky(Report, state.gpa, data, .{ .ignore_unknown_fields = true });
    if (!report.running) return .unavailable;
    const s = report.status;
    return if (s.open_turns != 0 or s.sending != 0 or s.queued != 0) .busy else .idle;
}

/// Appends the closing line and returns true once the reply holds as much as
/// one Rooms message carries.
fn full(out: *std.Io.Writer.Allocating) !bool {
    if (out.written().len <= 8000) return false;
    try out.writer.writeAll("More bots are managed here. Send status NAME to check one.");
    return true;
}

/// Unfinished deletions come first, so the cap never hides one.
pub fn list(state: Config, docker: Docker) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(state.gpa);
    for (try members.staged(state)) |name| {
        const item = try target(state, name) orelse continue;
        if (try full(&out)) return out.written();
        try out.writer.print("{s} · deletion incomplete. {s}\n", .{ name, try finishWords(state.gpa, item, name) });
    }
    for (try members.inventory(state, false)) |name| {
        // A live directory beside a retired one is listed above, as one name.
        if (try members.deleting(state, name)) continue;
        const member = try child(state, name);
        defer member.dir.close(state.io);
        const access = try mode(member) orelse continue;
        if (try full(&out)) return out.written();
        const status = if (access == .archived) "archived" else @tagName(try health(state, docker, member, name));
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
    const text = if (saved) |assignment| assignment.visible else "Ask the host operator to check the assignment file and its permissions.";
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
    if (try mode(member) != access) return withdrawn;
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

pub const Target = struct {
    /// Empty when the retired directory holds no `project-id`, or one the
    /// controller cannot read. Removal deletes that file after every volume.
    project: []const u8,
    access: Mode,
    /// Only `delete` reads it. A retired directory holds a grant already, and
    /// is `unreadable` when its `project-id` cannot be read.
    deletion: deletion.Grant,
    /// Deletion started and left `bots/.deleting-NAME`. Only `delete` applies.
    staged: bool = false,
    /// `bots/NAME` exists beside `bots/.deleting-NAME`, so the host settles
    /// the name. The deletion is `unreadable`, which blocks every effect.
    twin: bool = false,
};

pub fn target(state: Config, name: []const u8) !?Target {
    if (!members.validName(name) or eql(u8, name, admin.admin)) return null;
    // The retired directory records that the owner confirmed this deletion
    // under a valid grant. Finishing it reads nothing but its project.
    if (try members.deleting(state, name)) {
        // A retired entry the controller cannot read, or that is no directory
        // it can open, blocks only its own name. So does a live directory
        // beside it, which the owner may have restored before the deletion
        // finished.
        const blocked: Target = .{ .project = "", .access = .managed, .deletion = .unreadable, .staged = true };
        if (try members.occupied(state, name)) {
            var twin = blocked;
            twin.twin = true;
            return twin;
        }
        const retired = child(state, try members.stagedName(state.gpa, name)) catch |err| switch (err) {
            error.FileNotFound => return null,
            error.NotDir, error.SymLinkLoop, error.AccessDenied, error.PermissionDenied => return blocked,
            else => return err,
        };
        retired.dir.close(state.io);
        const project = members.projectIn(state, try members.stagedName(state.gpa, name), name) catch |err| switch (err) {
            error.BotNotInitialized => "",
            error.InvalidBotProject, error.AccessDenied, error.PermissionDenied, error.IsDir, error.StreamTooLong => return blocked,
            else => return err,
        };
        return .{ .project = project, .access = .managed, .deletion = .granted, .staged = true };
    }
    const member = child(state, name) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.SymLinkLoop => return null,
        else => return err,
    };
    defer member.dir.close(state.io);
    const access = try mode(member) orelse return null;
    const project = members.projectName(state, name) catch |err| switch (err) {
        error.InvalidBotProject, error.BotNotInitialized, error.AccessDenied, error.PermissionDenied, error.IsDir, error.StreamTooLong => return null,
        else => return err,
    };
    return .{ .project = project, .access = access, .deletion = try deletion.granted(state, member) };
}

/// Why the owner's confirmed deletion no longer holds.
const Lapse = enum {
    /// The controller no longer manages the bot.
    unmanaged,
    /// The bot's project is not the one the owner confirmed.
    project_changed,
    /// The bot no longer meets what deletion requires: the host's grant and
    /// standard private storage.
    ungranted,
    /// The controller can no longer read the bot's files.
    unreadable,
};

/// The cause when the bot is no longer one the owner's confirmation covers,
/// or null while the permission holds.
fn lapse(state: Config, name: []const u8, project: []const u8) !?Lapse {
    const item = try target(state, name) orelse return .unmanaged;
    return lapseOf(item, project);
}

/// The cause when `item` is not one the owner's confirmation covers, or null
/// while the permission holds. This body owns the order of the causes.
fn lapseOf(item: Target, project: []const u8) ?Lapse {
    if (!eql(u8, project, item.project)) return .project_changed;
    return switch (item.deletion) {
        .granted => null,
        .not_granted => .ungranted,
        .unreadable => .unreadable,
    };
}

/// What the owner reads when the permission lapsed after the bot stopped. The
/// reply ends with the way to run the bot again that works.
fn lapsedWords(state: Config, name: []const u8, cause: Lapse) ![]const u8 {
    const gpa = state.gpa;
    return switch (cause) {
        .ungranted => keptStopped(state, name, "The bot stopped, but it no longer meets what permanent deletion requires, a host grant and standard private storage. I left the data in place."),
        .unreadable => keptStopped(state, name, "The bot stopped, but I can no longer read its files. I left the data in place. Ask the host operator to check their permissions."),
        .project_changed => keptStopped(state, name, "The bot stopped, but its project changed. I left the data in place."),
        .unmanaged => keptStopped(state, name, try gpa.print("The bot stopped, but the host has taken {s} out of my management. I left the data in place.", .{name})),
    };
}

/// What the owner reads when the permission lapsed before the bot stopped.
/// Nothing changed, and each cause names its own next step.
fn lapsedUntouched(gpa: std.mem.Allocator, name: []const u8, cause: Lapse) ![]const u8 {
    return switch (cause) {
        .ungranted => gpa.print("{s} no longer meets what permanent deletion requires, a host grant and standard private storage, so nothing changed. Send delete {s} again to check.", .{ name, name }),
        .unreadable => gpa.print("I can no longer read the files of {s}, so nothing changed. Ask the host operator to check their permissions.", .{name}),
        .project_changed => gpa.print("The project of {s} changed after you asked, so nothing changed. Send delete {s} again for a new code.", .{ name, name }),
        .unmanaged => gpa.print("The host has taken {s} out of my management, so nothing changed. Send list to check.", .{name}),
    };
}

/// What every request but `delete` answers for a retired name.
pub fn incomplete(state: Config, name: []const u8) ![]const u8 {
    const item = try target(state, name) orelse return unknown;
    return state.gpa.print("Deletion of {s} is incomplete. {s}", .{ name, try finishWords(state.gpa, item, name) });
}

fn joined(gpa: std.mem.Allocator, names: []const []const u8) ![]const u8 {
    return std.mem.join(gpa, ", ", names);
}

/// The only path to permanent removal requires a project bound to an
/// approved code. Keep ordinary commands unable to reach this operation.
/// A name left half deleted resumes from its staged directory.
pub fn erase(inbox: admin.Inbox, dm: []const u8, name: []const u8, project: []const u8) ![]const u8 {
    const state = inbox.state;
    const docker = inbox.docker;
    const item = try target(state, name) orelse return lapsedUntouched(state.gpa, name, .unmanaged);
    if (item.deletion == .unreadable) return unreadableWords(state.gpa, item, name);
    if (lapseOf(item, project)) |cause| return lapsedUntouched(state.gpa, name, cause);
    if (item.staged) return resumeErase(inbox, dm, name, project);
    const member = try child(state, name);
    defer member.dir.close(state.io);
    const initial = try health(state, docker, member, name);
    switch (initial) {
        .busy => return busyDeleting(state.gpa, name),
        .unavailable => return unverifiedIdle(state.gpa, name),
        .idle, .stopped => {},
    }
    try inbox.reply(dm, try state.gpa.print("Checking {s}’s storage before deletion…", .{name}));
    _ = deletion.Storage.verify(state, docker, member, project, false) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => |fatal| return fatal,
        else => |refused| {
            log.err(state.io, "cannot verify private volumes for {s} ({s})", .{ name, @errorName(refused) });
            const words = deletion.refusal(refused);
            return state.gpa.print("{s} Nothing changed. {s}", .{ words.cause, try words.remedyFor(state.gpa, name) });
        },
    };
    switch (try health(state, docker, member, name)) {
        .busy => return busyDeleting(state.gpa, name),
        .unavailable => return unverifiedIdle(state.gpa, name),
        .idle => if (initial == .stopped) return startedDuringCheck(state.gpa, name),
        .stopped => {},
    }
    if (try lapse(state, name, project)) |cause| return lapsedUntouched(state.gpa, name, cause);
    try members.handle(state, docker, name, .down, &.{}, null, &.{});
    const storage = deletion.Storage.verify(state, docker, member, project, true) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => |fatal| return fatal,
        else => |refused| {
            log.err(state.io, "cannot verify detached volumes for {s} ({s})", .{ name, @errorName(refused) });
            const words = deletion.refusal(refused);
            return keptStopped(state, name, try state.gpa.print("The bot stopped. {s} I left the data in place. {s}", .{ words.cause, try words.remedyFor(state.gpa, name) }));
        },
    };
    // The last read of the permission before the rename answers for the stop and the detached check.
    if (try lapse(state, name, project)) |cause| return lapsedWords(state, name, cause);
    return conclude(inbox, name, project, storage, false);
}

/// What `delete` answers while the bot is working. Only `delete` is repeated,
/// because the confirmation code is spent.
fn busyDeleting(gpa: std.mem.Allocator, name: []const u8) ![]const u8 {
    return gpa.print("This bot is busy. Wait for its work to finish, then send delete {s} again.", .{name});
}

/// What `delete` answers when the bot's idleness cannot be read. Only `delete`
/// is repeated, because the confirmation code is spent.
fn unverifiedIdle(gpa: std.mem.Allocator, name: []const u8) ![]const u8 {
    return gpa.print("I could not verify {s} is idle, so nothing changed. Check list, then send delete {s} again.", .{ name, name });
}

/// What `delete` answers when a stopped bot started during the storage check.
/// Only `delete` is repeated, because the confirmation code is spent.
fn startedDuringCheck(gpa: std.mem.Allocator, name: []const u8) ![]const u8 {
    return gpa.print("{s} just started, so nothing changed. Send delete {s} again if you still want it deleted.", .{ name, name });
}

/// A refusal after the bot stopped leaves it stopped with its live directory,
/// and the reply ends with the way to run it again that works: `start` while
/// the controller manages the bot, otherwise the host operator.
fn keptStopped(state: Config, name: []const u8, refusal: []const u8) ![]const u8 {
    if (try target(state, name) == null) return state.gpa.print("{s} Ask the host operator to start it again.", .{refusal});
    return state.gpa.print("{s} Send start {s} to run it again.", .{ refusal, name });
}

fn resumeErase(inbox: admin.Inbox, dm: []const u8, name: []const u8, project: []const u8) ![]const u8 {
    const state = inbox.state;
    try inbox.reply(dm, try state.gpa.print("Finishing the deletion of {s}…", .{name}));
    const retired = try child(state, try members.stagedName(state.gpa, name));
    defer retired.dir.close(state.io);
    const remaining = deletion.Storage.verifyRemaining(state, inbox.docker, retired, name, project) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => |fatal| return fatal,
        else => |refused| {
            log.err(state.io, "cannot verify the remaining volumes of {s} ({s})", .{ name, @errorName(refused) });
            const words = deletion.refusal(refused);
            return state.gpa.print("{s} Deletion is still incomplete, and I removed nothing this time. {s}", .{ words.cause, try words.finishFor(state.gpa, name) });
        },
    };
    const storage = switch (remaining) {
        .storage => |found| found,
        .unrecorded => |held| {
            log.err(state.io, "the retired directory of {s} records no project and Docker holds {s}", .{ name, try joined(state.gpa, held) });
            return state.gpa.print("Deletion of {s} is still incomplete. Docker still holds {s}, and the retired directory does not record its project, so I can't remove them. The host operator can {s}", .{ name, try joined(state.gpa, held), members.delete_on_host });
        },
    };
    return conclude(inbox, name, project, storage, true);
}

fn conclude(inbox: admin.Inbox, name: []const u8, project: []const u8, storage: deletion.Storage, resumed: bool) ![]const u8 {
    const state = inbox.state;
    const finish = storage.erase(state, inbox.docker, name, resumed) catch |err| {
        if (err == error.Canceled) return err;
        log.err(state.io, "deleting {s} failed ({s})", .{ name, @errorName(err) });
        return state.gpa.print("Deletion did not finish. Send list to check {s}. If it says deletion incomplete, send delete {s} to finish it. If it says stopped, send start {s} to run it again.", .{ name, name, name });
    };
    switch (finish) {
        .not_retired => {
            std.debug.assert(!resumed);
            return keptStopped(state, name, "The bot stopped, but its folder on the host could not be retired, so nothing was removed. Ask the host operator to check the bots folder.");
        },
        .deleted => {
            if (project.len == 0) log.info(state.io, "permanently deleted {s}", .{name}) else log.info(state.io, "permanently deleted {s} (project {s})", .{ name, project });
            inbox.history.archived(name);
            return state.gpa.print("Permanently deleted {s} and its local data. Backups and other people’s message history are unchanged.", .{name});
        },
        .incomplete => |left| {
            const volumes = try joined(state.gpa, left);
            const retry = try sendDelete(state.gpa, name);
            if (resumed) return state.gpa.print("Deletion of {s} is still incomplete. Docker still holds {s}. {s} If it keeps failing, the host operator can read Docker’s error in the controller’s log or {s}", .{ name, volumes, retry, members.delete_on_host });
            return state.gpa.print("Deletion of {s} is incomplete. Docker may still hold {s}. {s}", .{ name, volumes, retry });
        },
        .directory_remains => return state.gpa.print("{s}’s volumes are deleted, but I couldn't remove its folder bots/.deleting-{s} on the host. Ask the host operator to remove that folder. Send delete {s} to try again.", .{ name, name, name }),
    }
}

/// Both a direct status request and a planner lookup see the same public
/// assignment. Local instructions and private conversations stay on the host.
pub fn inspect(state: Config, docker: Docker, name: []const u8) ![]const u8 {
    if (!members.validName(name)) return error.InvalidAdminAction;
    if (try members.deleting(state, name)) return incomplete(state, name);
    if (!try state.exists(try state.gpa.print("bots/{s}", .{name}))) return unknown;
    const member = try child(state, name);
    defer member.dir.close(state.io);
    const access = try mode(member) orelse return "This member is outside my management permissions.";
    return describe(state, docker, member, name, access);
}

pub fn operate(inbox: admin.Inbox, dm: []const u8, cmd: policy.Command, rooms: []const []const u8) ![]const u8 {
    const state = inbox.state;
    const docker = inbox.docker;
    const name = cmd.name;
    switch (cmd.action) {
        .list => return list(state, docker),
        .help, .history, .confirm, .cancel, .delete => return error.InvalidAdminAction,
        .status => return inspect(state, docker, name),
        .create, .start, .stop, .restart, .remove, .restore, .role, .give => {},
    }
    if (try members.deleting(state, name)) return incomplete(state, name);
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
        try enroll(state, name, template, cmd.role);
        // Registration owns the identity even if joining a room needs a retry.
        inbox.history.focus(name);
    } else if (!exists) return unknown;
    const member = try child(state, name);
    defer member.dir.close(state.io);
    const access = try mode(member) orelse return "This member is outside my management permissions.";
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
    if (try mode(member) != access) return withdrawn;
    switch (try health(state, docker, member, name)) {
        .busy => return busy,
        .unavailable => return unavailable,
        .idle => if (current == .stopped) return "This bot just started. Send list to check its status.",
        .stopped => {},
    }
    if (cmd.action == .stop or cmd.action == .remove or cmd.action == .restart) {
        try members.handle(state, docker, name, .down, &.{}, null, &.{});
        if (cmd.action == .remove) {
            try setPhase(member, .archived);
            inbox.history.archived(name);
            return state.gpa.print("Archived {s}. Use restore {s} to recover it.", .{ name, name });
        }
        if (cmd.action == .stop) return state.gpa.print("Stopped {s}.", .{name});
    }
    if (try mode(member) != access) return withdrawn;
    // Once restoration starts, a lost Compose receipt may mean a running
    // agent. Let status, stop and start observe and recover the actual state.
    if (access == .archived) try setPhase(member, .managed);
    members.handle(state, docker, name, .up, if (access == .provisioning) rooms else &.{}, null, &.{}) catch |err| switch (err) {
        error.DockerTimedOut, error.DockerCommandFailed, error.MemberSessionCommandFailed => {
            return state.gpa.print("I couldn't confirm that {s} started. Send status {s} to check. If it’s stopped, retry with start {s}.", .{ name, name, name });
        },
        else => return err,
    };
    if (try mode(member) == null) return withdrawn;
    if (access == .provisioning) try setPhase(member, .managed);
    return receipt(state, docker, member, name, "");
}
