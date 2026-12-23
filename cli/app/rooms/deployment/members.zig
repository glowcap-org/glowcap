//! A named bot is a Compose project alongside the Rooms deployment. Only its
//! session joins the directory network. The project id stays with its private
//! host files so moving a deployment retains the same containers and volumes.
//! A deletion in progress holds the bot's name under its retired directory.
const std = @import("std");
const Config = @import("config.zig").Config;
const Docker = @import("docker.zig").Client;
const Parsed = @import("../../../cmd/types.zig").Parsed;
const log = @import("../../../operability/log.zig");
const operations = @import("operations.zig");
const stdout = @import("../../../argv.zig").writeStdout;

/// The image every member's agent runs unless the member's own override names
/// another. `bots up` builds it from the deployment's `bot-image/Dockerfile`
/// on the image `up` selected, so a member follows the deployment's version
/// at its next start. Compose reads the name as `GLOWCAP_ROOMS_AGENT_IMAGE`.
pub const agent_image = "glowcap-rooms-member-bot";
const agent_context = "bot-image";

pub const Verb = enum {
    admin,
    init,
    up,
    status,
    down,
    logs,
    inspect,
    drive,
    session,

    pub fn mutating(verb: Verb) bool {
        return switch (verb) {
            .init, .up, .down => true,
            else => false,
        };
    }
};

pub fn perform(state: Config, docker: Docker, parsed: *Parsed, verb: Verb) !void {
    if (verb == .admin) return @import("admin.zig").serve(state, docker, if (parsed.repeated.get("room")) |values| values.items else &.{});
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    const names = if (parsed.positionals.len == 0 and verb == .status) try inventory(state, .active) else if (verb == .session or verb == .drive) parsed.positionals[0..1] else parsed.positionals;
    for (names) |nick| {
        if (!validName(nick)) {
            log.err(state.io, "choose a bot nickname of 1 to 32 lowercase letters, digits or hyphens, beginning with a letter or digit. Room-wide mentions are reserved", .{});
            return error.InvalidBotName;
        }
        if ((try seen.getOrPut(state.gpa, nick)).found_existing) return error.DuplicateBotName;
    }
    if (verb == .drive) {
        const nick = names[0];
        const seat = parsed.positionals[1];
        if (!validName(seat)) {
            log.err(state.io, "choose a unique seat of 1 to 32 lowercase letters, digits or hyphens, starting with a letter or digit", .{});
            return error.InvalidBotSeat;
        }
        const id = try state.gpa.print("--id=drive-{s}", .{seat});
        const label = try state.gpa.print("--label=Driving {s} ({s})", .{ nick, seat });
        const command: []const []const u8 = if (parsed.flagBool("stop")) &.{ "access", "revoke", id } else &.{ "access", "issue", id, label, "--rights=collaborator" };
        return handle(state, docker, nick, .session, &.{}, null, command);
    }
    if (verb == .status) {
        if (parsed.positionals.len == 0) return showStatus(state, docker, names, try staged(state));
        // A name whose deletion is unfinished has no project to read, so it
        // is shown as the bare form shows it.
        var live: std.ArrayList([]const u8) = .empty;
        var retired: std.ArrayList([]const u8) = .empty;
        for (names) |nick| {
            const unfinished = try deleting(state, nick);
            if (unfinished) try retired.append(state.gpa, nick);
            if (!unfinished or try state.exists(try std.Io.Dir.path.join(state.gpa, &.{ "bots", nick }))) try live.append(state.gpa, nick);
        }
        return showStatus(state, docker, live.items, retired.items);
    }
    const rooms: []const []const u8 = if (parsed.repeated.get("room")) |values| values.items else &.{};
    for (rooms) |room| if (room.len == 0) return error.EmptyRoomName;
    const locator = parsed.flagString("locator");
    if (locator) |url| if (url.len == 0) return error.EmptyLocator;
    if (verb == .init or verb == .up) {
        for (names) |nick| try checkSaved(state, nick);
        try agentDockerfile(state);
    }
    if (verb == .up) try buildAgent(state, docker);
    for (names) |nick| {
        handle(state, docker, nick, verb, rooms, locator, if (verb == .session) parsed.positionals[1..] else &.{}) catch |err| {
            log.err(state.io, "bot {s}: {s} failed ({s}). Previously processed members keep their state", .{ nick, @tagName(verb), @errorName(err) });
            return err;
        };
    }
}

/// The operator's copy of the agents' Dockerfile, made once from the installed
/// example and never rewritten, as the override is. Its build arguments choose
/// the agent, so the operator edits them here.
pub fn agentDockerfile(state: Config) !void {
    const dockerfile = agent_context ++ "/Dockerfile";
    if (try state.exists(dockerfile)) return;
    const context = try state.dir.createDirPathOpen(state.io, agent_context, .{});
    context.close(state.io);
    state.write(dockerfile, try state.template("bot.Dockerfile.example"), false) catch |err| switch (err) {
        // tolerant: a concurrent `bots init` made the same copy first.
        error.PathAlreadyExists => {},
        else => return err,
    };
}

/// One build per `bots up`, before any member starts. Docker's layer cache
/// makes an unchanged Dockerfile on an unchanged selection a few seconds.
pub fn buildAgent(state: Config, docker: Docker) !void {
    try operations.tagSelected(docker);
    const context = try std.Io.Dir.path.join(state.gpa, &.{ state.path, agent_context });
    docker.run(&.{ "build", "--tag", agent_image, context }, 1800) catch |err| {
        log.err(state.io, "could not build the agents' image from {s}/Dockerfile. No member was started", .{context});
        return err;
    };
}

fn alphabetical(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

pub fn inventory(state: Config, mode: enum { active, backup, reset }) ![]const []const u8 {
    const require_id = mode != .active;
    const dir = state.dir.openDir(state.io, "bots", .{ .iterate = true, .follow_symlinks = !require_id }) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer dir.close(state.io);
    var entries = dir.iterate();
    var names: std.ArrayList([]const u8) = .empty;
    while (try entries.next(state.io)) |entry| {
        if (entry.kind == .sym_link and require_id and validName(entry.name)) {
            log.err(state.io, "back up the member directory at bots/{s} and its symlink target together", .{entry.name});
            return error.LinkedMemberDirectory;
        }
        if (entry.kind != .directory or !validName(entry.name)) continue;
        const id = try std.Io.Dir.path.join(state.gpa, &.{ "bots", entry.name, "project-id" });
        if (!try state.exists(id)) {
            if (!require_id) continue;
            // A reset can leave sign-in files ready for a new project before up succeeds.
            if (mode == .reset) {
                const member = try dir.openDir(state.io, entry.name, .{ .iterate = true, .follow_symlinks = false });
                defer member.close(state.io);
                var files = member.iterate();
                const first = try files.next(state.io) orelse continue;
                if (first.kind == .directory and std.mem.eql(u8, first.name, "agent-home") and try files.next(state.io) == null) continue;
            }
            log.err(state.io, "restore {s} before continuing", .{id});
            return error.BotProjectMissing;
        }
        try names.append(state.gpa, try state.gpa.dupe(u8, entry.name));
    }
    std.mem.sort([]const u8, names.items, {}, alphabetical);
    return names.items;
}

pub fn validName(nick: []const u8) bool {
    if (nick.len == 0 or nick.len > 32 or nick[0] == '-') return false;
    for (nick) |c| if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and c != '-') return false;
    for ([_][]const u8{ "room", "here", "all", "everyone", "channel" }) |name| if (std.mem.eql(u8, name, nick)) return false;
    return true;
}

pub fn handle(state: Config, docker: Docker, nick: []const u8, verb: Verb, rooms: []const []const u8, locator: ?[]const u8, command: []const []const u8) !void {
    const path = try std.Io.Dir.path.join(state.gpa, &.{ state.path, "bots", nick });
    const dir = if (verb == .init or verb == .up)
        try std.Io.Dir.cwd().createDirPathOpen(state.io, path, .{ .permissions = .fromMode(0o700) })
    else
        std.Io.Dir.cwd().openDir(state.io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => return if (try deleting(state, nick)) refuseUnfinished(state, nick) else err,
            else => return err,
        };
    defer dir.close(state.io);
    const member: Config = .{ .io = state.io, .gpa = state.gpa, .dir = dir, .path = path, .templates = state.templates };
    // One member at a time, in the operator's order. Two lists can overlap
    // without holding one member's lease while trying to acquire another's.
    const state_lock = @import("../../../operability/state_lock.zig");
    var lock: ?state_lock.Guard = if (verb.mutating()) try state_lock.tryAcquire(member.io, member.path) else null;
    defer if (lock) |*guard| guard.deinit();
    if (verb == .init or verb == .up) {
        if (verb == .up and try member.exists("admin-inbox")) return error.ReservedAdminInbox;
        try prepare(member);
        // Docker will key volumes and a session grant to this project ID.
        // Commit its path through the configured deployment, including on a
        // retry where a failed sync may have left a visible directory entry.
        try member.syncDirectory(".");
        try state.syncDirectory("bots");
        try state.syncDirectory(".");
    }
    const project = try projectName(state, nick);
    if (verb == .init and rooms.len == 0 and locator == null and !try member.exists("admin-inbox")) {
        try stdout(state.io, try state.gpa.print("{s}: configure {s}/bot.env and {s}/agent-home\n", .{ nick, path, path }));
        return;
    }
    const compose = try composeFor(state, member, docker, project);
    if (verb != .session and verb != .inspect) try stdout(state.io, try state.gpa.print("{s}\n", .{nick}));
    switch (verb) {
        .init, .up => {
            if (verb == .up and compose.overrides) {
                const selected = try compose.model();
                defer selected.deinit();
                try @import("agent_home.zig").prepare(member, selected);
            }
            try provision(member, compose, nick, rooms, locator);
            if (verb == .up) try compose.run(&.{ "up", "-d", "--wait", "--wait-timeout", "120", "bot" }, 150);
        },
        .status, .admin, .drive => unreachable,
        .session => {
            // Keep a nested command's positional arguments after its own --.
            // Session ready reads a file and takes no workspace flag.
            const end = for (command, 0..) |arg, index| {
                if (std.mem.eql(u8, arg, "--")) break index;
            } else command.len;
            const dir_flag: []const []const u8 = if (std.mem.eql(u8, command[0], "ready")) &.{} else &.{"--dir=/session-state"};
            const operands = try std.mem.concat(state.gpa, []const u8, &.{ command[0..end], dir_flag, command[end..] });
            return std.process.replace(state.io, .{ .argv = try docker.args(try compose.sessionArgs(operands)), .environ_map = docker.environ });
        },
        .logs => {
            try compose.run(&.{ "logs", "--tail", "100" }, 30);
            try agentLogHint(state, docker, project, nick);
        },
        .inspect => compose.run(&.{ "exec", "-T", "bot", "/runtime/bin/glowcap", "apps", "rooms", "bot", "status", "--dir=/bot-state" }, 30) catch |err| {
            log.err(state.io, "could not read {s}'s bot status. Check deployment bots logs {s} with the same --dir for startup errors", .{ nick, nick });
            agentLogHint(state, docker, project, nick) catch |cause| log.err(state.io, "could not locate the retained bot container ({s})", .{@errorName(cause)});
            return err;
        },
        .down => try compose.run(&.{"down"}, 120),
    }
}

const service_container_filter = "label=com.docker.compose.oneoff=False";

fn agentLogHint(state: Config, docker: Docker, project: []const u8, nick: []const u8) !void {
    const project_filter = try state.gpa.print("label=com.docker.compose.project={s}", .{project});
    const id = try docker.query(&.{ "ps", "--all", "--quiet", "--no-trunc", "--filter", project_filter, "--filter", "label=com.docker.compose.service=bot", "--filter", service_container_filter });
    if (id.len == 64 and isHex(id)) {
        log.writeMsg(state.io, try state.gpa.print("Read {s}'s saved agent log: docker cp {s}:/bot-state/bot.log - | tar -xOf - | tail -n 100\n", .{ nick, id }));
    } else {
        log.writeMsg(state.io, try state.gpa.print("To find {s}'s retained bot.log, run deployment backup-plan with the same --dir and locate its bot:/bot-state mount.\n", .{nick}));
    }
}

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

pub const Health = enum { stopped, busy, idle, unavailable };

pub fn health(state: Config, docker: Docker, member: Config, name: []const u8) !Health {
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
    const project = try projectName(state, name);
    const compose = try composeFor(state, member, docker, project);
    const id = try docker.query(try compose.args(&.{ "ps", "-q", "bot" }));
    if (id.len == 0) return .stopped;
    const data = try docker.privateQuery(try compose.args(&.{ "exec", "-T", "bot", "/runtime/bin/glowcap", "apps", "rooms", "bot", "status", "--dir=/bot-state" }));
    return reportedHealth(state, data);
}

pub fn reportedHealth(state: Config, data: []const u8) !Health {
    const Report = struct { running: bool, status: struct { open_turns: u64, sending: u64, queued: u64 } };
    const report = try std.json.parseFromSliceLeaky(Report, state.gpa, data, .{ .ignore_unknown_fields = true });
    if (!report.running) return .unavailable;
    const s = report.status;
    return if (s.open_turns != 0 or s.sending != 0 or s.queued != 0) .busy else .idle;
}

pub fn composeFor(state: Config, member: Config, docker: Docker, project: []const u8) !Compose {
    var args: std.ArrayList([]const u8) = .empty;
    try args.appendSlice(state.gpa, &.{ "compose", "--project-name", project, "--project-directory", member.path, "-f", try std.Io.Dir.path.join(state.gpa, &.{ state.templates, "member.compose.yml" }) });
    const base_count = args.items.len;
    for ([_]Config{ state, member, member }, [_][]const u8{ "bots.override.yml", "compose.override.yml", "workspace.compose.yml" }) |owner, name| {
        if (try owner.exists(name)) try args.appendSlice(state.gpa, &.{ "-f", try std.Io.Dir.path.join(state.gpa, &.{ owner.path, name }) });
    }
    return .{ .docker = docker, .base = args.items, .overrides = args.items.len > base_count };
}

pub fn projectName(state: Config, nick: []const u8) ![]const u8 {
    return projectIn(state, nick, nick);
}

/// Every member's Compose project name starts with this, then its nickname.
pub const project_prefix = "glowcap-member-";

/// The project of `nick` whose files sit in `bots/DIRECTORY`, which is the
/// staged directory while a deletion is unfinished.
pub fn projectIn(state: Config, directory: []const u8, nick: []const u8) ![]const u8 {
    const path = try std.Io.Dir.path.join(state.gpa, &.{ "bots", directory, "project-id" });
    const id = try state.read(path) orelse return error.BotNotInitialized;
    if (id.len != 32 or !isHex(id)) return error.InvalidBotProject;
    return state.gpa.print("{s}{s}-{s}", .{ project_prefix, nick, id });
}

/// Docker reports all service states at one instant. Match its Compose
/// project labels against the selected deployment's saved identities.
fn showStatus(state: Config, docker: Docker, names: []const []const u8, unfinished: []const []const u8) !void {
    if (names.len == 0 and unfinished.len == 0) return stdout(state.io, "No named bots initialized.\n");
    if (names.len != 0) try showMembers(state, docker, names);
    for (unfinished) |nick| try stdout(state.io, try state.gpa.print("{s}\n  deletion incomplete. " ++ finish_on_host ++ "\n", .{ nick, nick }));
}

/// The deployment guide section that finishes a deletion without bot-admin.
pub const delete_on_host = "follow Delete a member on the host in the deployment members guide.";
/// How an unfinished deletion is finished, for a host message that names the bot twice.
pub const finish_on_host = "Send delete {s} to bot-admin, or " ++ delete_on_host;

fn showMembers(state: Config, docker: Docker, names: []const []const u8) !void {
    const Status = struct { bot: ?[]const u8 = null, session: ?[]const u8 = null };
    const statuses = try state.gpa.alloc(Status, names.len);
    @memset(statuses, .{});
    var projects: std.StringHashMapUnmanaged(usize) = .empty;
    for (names, 0..) |nick, index| try projects.put(state.gpa, try projectName(state, nick), index);
    const format = "{{.Label \"com.docker.compose.project\"}}\t{{.Label \"com.docker.compose.service\"}}\t{{.Status}}";
    const result = try docker.query(&.{ "ps", "--all", "--filter", "label=org.glowcap.rooms.member=true", "--filter", service_container_filter, "--format", format });
    var lines = std.mem.tokenizeScalar(u8, result, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, '\t');
        const index = projects.get(fields.first()) orelse continue;
        const service = fields.next() orelse continue;
        const status = fields.rest();
        if (std.mem.eql(u8, service, "bot")) statuses[index].bot = status;
        if (std.mem.eql(u8, service, "member-session")) statuses[index].session = status;
    }
    for (names, statuses) |nick, status| {
        try stdout(state.io, try state.gpa.print("{s}\n  bot: {s}\n  member-session: {s}\n", .{ nick, status.bot orelse "stopped", status.session orelse "stopped" }));
    }
}

pub fn isHex(bytes: []const u8) bool {
    for (bytes) |c| if (!std.ascii.isDigit(c) and (c < 'a' or c > 'f')) return false;
    return true;
}

/// A session-only inbox has no link. Its marker still binds it to the
/// saved project, so never silently replace its identity during recovery.
fn checkProject(member: Config) !void {
    if (!try member.exists("project-id") and (try member.exists("bot-link") or try member.exists("admin-inbox"))) {
        log.err(member.io, "restore the member's saved project-id before starting its session. The session belongs to the original project", .{});
        return error.BotProjectMissing;
    }
}

pub const staged_prefix = ".deleting-";

/// A deletion renames `bots/NAME` to this directory before it removes any
/// volume, so the directory is the durable record that deletion is unfinished.
pub fn stagedName(gpa: std.mem.Allocator, nick: []const u8) ![]const u8 {
    return std.mem.concat(gpa, u8, &.{ staged_prefix, nick });
}

/// Whether any entry, of any kind, holds `bots/.deleting-NAME`. Such an entry
/// reserves the name and marks its deletion unfinished, as `staged` lists it.
pub fn deleting(state: Config, nick: []const u8) !bool {
    return occupied(state, try stagedName(state.gpa, nick));
}

/// Whether any entry, of any kind, holds `bots/NAME`. A link is not followed.
pub fn occupied(state: Config, name: []const u8) !bool {
    _ = state.dir.statFile(state.io, try std.Io.Dir.path.join(state.gpa, &.{ "bots", name }), .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

/// The names whose deletion started and did not finish, in order.
pub fn staged(state: Config) ![]const []const u8 {
    const dir = state.dir.openDir(state.io, "bots", .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer dir.close(state.io);
    var entries = dir.iterate();
    var names: std.ArrayList([]const u8) = .empty;
    while (try entries.next(state.io)) |entry| {
        if (!std.mem.startsWith(u8, entry.name, staged_prefix)) continue;
        const nick = entry.name[staged_prefix.len..];
        if (validName(nick)) try names.append(state.gpa, try state.gpa.dupe(u8, nick));
    }
    std.mem.sort([]const u8, names.items, {}, alphabetical);
    return names.items;
}

/// The host's refusal of a verb that needs `bots/NAME` while only the retired
/// directory holds the name.
fn refuseUnfinished(state: Config, nick: []const u8) error{BotDeletionIncomplete} {
    log.err(state.io, "deleting {s} did not finish. " ++ finish_on_host, .{ nick, nick });
    return error.BotDeletionIncomplete;
}

fn checkSaved(state: Config, nick: []const u8) !void {
    if (try deleting(state, nick)) return refuseUnfinished(state, nick);
    const path = try std.Io.Dir.path.join(state.gpa, &.{ state.path, "bots", nick });
    const dir = std.Io.Dir.cwd().openDir(state.io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(state.io);
    try checkProject(.{ .io = state.io, .gpa = state.gpa, .dir = dir, .path = path, .templates = state.templates });
}

pub fn prepare(member: Config) !void {
    try checkProject(member);
    const has_project = try member.exists("project-id");
    const home = try member.dir.createDirPathOpen(member.io, "agent-home", .{ .permissions = .fromMode(0o700) });
    home.close(member.io);
    const instructions = try member.dir.createDirPathOpen(member.io, "instructions", .{ .permissions = .fromMode(0o700) });
    instructions.close(member.io);
    if (!try member.exists("instructions/role.md")) try member.write("instructions/role.md", "", false);
    if (!try member.exists("bot.env")) try member.write("bot.env", "GLOWCAP_ROOMS_BOT_HARNESS=claude\nGLOWCAP_ROOMS_BOT_PERMISSION=safe\n", false);
    if (!has_project) {
        var bytes: [16]u8 = undefined;
        try member.io.randomSecure(&bytes);
        try member.write("project-id", &std.fmt.bytesToHex(bytes, .lower), false);
    }
}

const Selected = @import("volumes.zig").Selected;

const Compose = struct {
    docker: Docker,
    base: []const []const u8,
    overrides: bool,

    pub fn args(self: Compose, extra: []const []const u8) ![]const []const u8 {
        return std.mem.concat(self.docker.gpa, []const u8, &.{ self.base, extra });
    }

    pub fn model(self: Compose) !Selected {
        return Selected.loadArgs(self.docker, try self.args(&.{ "config", "--format", "json" }));
    }

    fn run(self: Compose, extra: []const []const u8, seconds: i64) !void {
        try self.docker.run(try self.args(extra), seconds);
    }

    fn sessionArgs(self: Compose, extra: []const []const u8) ![]const []const u8 {
        const prefix: []const []const u8 = &.{ "exec", "-T", "member-session", "/runtime/bin/glowcap", "apps", "rooms", "session" };
        return std.mem.concat(self.docker.gpa, []const u8, &.{ self.base, prefix, extra });
    }

    pub fn session(self: Compose, extra: []const []const u8, seconds: i64) ![]const u8 {
        return self.docker.sessionResult(try self.sessionArgs(extra), seconds);
    }
};

fn provision(member: Config, compose: Compose, nick: []const u8, rooms: []const []const u8, locator: ?[]const u8) !void {
    const nickname = try member.read("session-nick") orelse nick;
    if (!validName(nickname)) return error.InvalidBotName;
    const has_link = try member.exists("bot-link");
    try compose.run(&.{ "up", "-d", "--wait", "--wait-timeout", "120", "member-session" }, 150);
    var join: std.ArrayList([]const u8) = .empty;
    try join.appendSlice(member.gpa, &.{ "join", "--dir=/session-state", try member.gpa.print("--nick={s}", .{nickname}), "--exact-nick" });
    if (locator) |url| {
        try join.append(member.gpa, try member.gpa.print("--locator={s}", .{url}));
    } else if (!has_link) {
        try join.append(member.gpa, "--home-locator=http://directory:8080/locator");
    }
    const with_room = rooms.len != 0;
    if (with_room) try join.append(member.gpa, "--existing-room");
    // One ordinary join per room. Each has a finite watchdog independent
    // of the list length, and an interrupted rollout retains its progress.
    for (0..@max(1, rooms.len)) |index| {
        if (with_room) try join.append(member.gpa, try member.gpa.print("--room={s}", .{rooms[index]}));
        // This bounds the operator's wait. The session owns any admission
        // already submitted, including its revision retries and final result.
        _ = compose.session(join.items, 120) catch |err| {
            if (err == error.DockerTimedOut) {
                log.err(member.io, "waited 120 seconds for {s}. The session may still finish this join. Check deployment bots session {s} -- status before retrying", .{ nick, nick });
            } else {
                log.err(member.io, "could not confirm {s}'s nickname and memberships. Check the locator, nickname availability and room admission. Inspect the session with deployment bots session {s} -- status", .{ nick, nick });
            }
            return err;
        };
        if (with_room) {
            _ = join.pop();
            try stdout(member.io, try member.gpa.print("{s}: confirmed room {d} of {d}\n", .{ nick, index + 1, rooms.len }));
        }
    }
    // The host reads the inbox directly. No agent needs a collaborator grant.
    if (!has_link and !try member.exists("admin-inbox")) {
        const link = compose.session(&.{ "access", "issue", "--dir=/session-state", "--label=bot", "--id=deployment-bot", "--rights=collaborator", "--allow=readFile" }, 55) catch |err| {
            log.err(member.io, "inspect the saved grant with deployment bots session {s} -- access list. See Recover a missing member link in the deployment guide", .{nick});
            return err;
        };
        const Grant = struct { ok: bool, id: []const u8, link: []const u8 };
        const issued = try std.json.parseFromSlice(Grant, member.gpa, link, .{ .ignore_unknown_fields = true });
        if (!issued.value.ok or !std.mem.eql(u8, issued.value.id, "deployment-bot") or !std.mem.startsWith(u8, issued.value.link, "ocapn://")) return error.InvalidGrantResponse;
        errdefer log.err(member.io, "the session issued deployment-bot. Check whether bot-link was saved before retrying setup. See Recover a missing member link in the deployment guide", .{});
        try member.write("bot-link", issued.value.link, false);
        try member.syncDirectory(".");
    }
}
