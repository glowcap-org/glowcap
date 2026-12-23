//! Local controller adapter. A host may approve one saved removal. The
//! member tree, Docker checks and irreversible rename are shared with admin.
const std = @import("std");
const Config = @import("config.zig").Config;
const Docker = @import("docker.zig").Client;
const members = @import("members.zig");
const deletion = @import("deletion.zig");
const Storage = deletion.Storage;
const stdout = @import("../../../argv.zig").writeStdout;
const eql = std.mem.eql;

const inventory = @import("retire_inventory.zig");
const Checkout = struct {
    name: []const u8,
    inode: u64,
    fn before(_: void, a: Checkout, b: Checkout) bool {
        return std.mem.lessThan(u8, a.name, b.name);
    }
};

fn checkouts(member: Config) ![]const Checkout {
    const dir = member.dir.openDir(member.io, "projects", .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer dir.close(member.io);
    var items: std.ArrayList(Checkout) = .empty;
    var entries = dir.iterate();
    while (try entries.next(member.io)) |entry| {
        if (entry.kind != .directory or entry.name.len > 64 or !std.ascii.isAlphanumeric(entry.name[0]) or items.items.len >= 256) return error.CustomMember;
        for (entry.name) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return error.CustomMember;
        const stat = try dir.statFile(member.io, entry.name, .{ .follow_symlinks = false });
        if (stat.kind != .directory) return error.CustomMember;
        try items.append(member.gpa, .{ .name = try member.gpa.dupe(u8, entry.name), .inode = @intCast(stat.inode) });
    }
    std.mem.sort(Checkout, items.items, {}, Checkout.before);
    return items.items;
}

// A sign-in or workspace directory can be replaced independently of the
// member. A staged retry may already have removed any of these directories.
fn directoryId(member: Config, path: []const u8) !?u64 {
    const stat = member.dir.statFile(member.io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    if (stat.kind != .directory) return error.CustomMember;
    return @intCast(stat.inode);
}

const Plan = struct {
    generation: []const u8,
    directory: []const u8,
    inode: u64,
    project: []const u8,
    retired: bool,
    outstanding: ?[64]u8,
    home: ?u64,
    instructions: ?u64,
    projects: ?u64,
    workspaces: []const Checkout,
    services: inventory.Services,
    running: bool,
    session_running: bool,
    verifier: ?[]const u8,
    storage: Storage,

    fn digest(self: Plan, gpa: std.mem.Allocator) ![64]u8 {
        var hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(try std.json.Stringify.valueAlloc(gpa, self, .{}), &hash, .{});
        return std.fmt.bytesToHex(hash, .lower);
    }
};

fn reply(state: Config, value: anytype) !void {
    try stdout(state.io, try std.json.Stringify.valueAlloc(state.gpa, value, .{}));
}

fn refused(state: Config, reason: []const u8) !void {
    return reply(state, .{ .ok = false, .summary = reason });
}

// The live release checks work before stopping the agent. Local-only
// removal has no release phase, so it must check for work here.
fn agentActive(state: Config, docker: Docker, bot: ?[]const u8, verify_release: bool) !bool {
    const id = bot orelse return false;
    const status = try docker.query(&.{ "container", "inspect", "--format", "{{.State.Status}}", id });
    if (eql(u8, status, "exited") or eql(u8, status, "created")) return false;
    if (verify_release and (eql(u8, status, "running") or eql(u8, status, "restarting"))) return true;
    if (!eql(u8, status, "running")) return error.BotUnavailable;
    const data = try docker.privateQuery(&.{ "exec", id, "/runtime/bin/glowcap", "apps", "rooms", "bot", "status", "--dir=/bot-state" });
    switch (try members.reportedHealth(state, data)) {
        .busy => return error.BotBusy,
        .unavailable, .stopped => return error.BotUnavailable,
        .idle => return true,
    }
}

// A local-only deletion may abandon an unconfirmed departure. Require
// review of that exact record without printing its private seat identity.
fn outstanding(member: Config) !?[64]u8 {
    const kind = try deletion.kind(member, "release.json") orelse return null;
    if (kind != .file) return error.CustomMember;
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(try member.read("release.json") orelse return error.MemberChanged, &hash, .{});
    return std.fmt.bytesToHex(hash, .lower);
}

fn inspect(state: Config, docker: Docker, name: []const u8, generation: []const u8, detached: bool, verify_release: bool) !?Plan {
    const snapshot = try inventory.Inventory.read(docker);
    const found = try snapshot.find(state, name) orelse return null;
    if (detached and (found.services.bot != null or found.services.session != null)) return error.ForeignContainer;
    const retired = found.retired;
    const project = found.project;
    const key = if (retired) try members.stagedName(state.gpa, name) else name;
    const member = try members.child(state, key);
    defer member.dir.close(state.io);
    const release_image = if (verify_release) try state.image() orelse return error.InvalidImageSelection else null;
    var running = false;
    const storage = if (retired) switch (try Storage.verifyRemaining(state, docker, member, name, project)) {
        .storage => |remaining| remaining,
        .unrecorded => return error.OrphanVolumes,
    } else blk: {
        if (try deletion.check(state, member, .host) != .granted) return error.CustomMember;
        if (!detached) running = try agentActive(state, docker, found.services.bot, verify_release);
        const checked = try Storage.verifyServices(state, docker, member, project, detached, found.services, release_image);
        if (!detached and running != try agentActive(state, docker, found.services.bot, verify_release)) return error.MemberChanged;
        break :blk checked;
    };
    var stamps: usize = 0;
    for (storage.created) |stamp| if (stamp != null and stamp.?.len != 0) {
        stamps += 1;
    };
    if (stamps != storage.present.len or found.volumes != stamps) return error.VolumeChanged;
    var verifier: ?[]const u8 = null;
    if (verify_release) {
        // Lost volumes are indistinguishable from a never-started bot.
        // Only an already staged deletion may proceed without its store.
        const session_name = try state.gpa.print("{s}_session-state", .{project});
        for (storage.present) |volume| {
            if (eql(u8, volume, session_name)) {
                verifier = release_image;
                break;
            }
        } else if (!retired) return error.MissingStore;
    }
    return .{
        .generation = generation,
        .directory = member.path,
        .inode = @intCast((try member.dir.statFile(state.io, ".", .{})).inode),
        .project = project,
        .retired = retired,
        .outstanding = try outstanding(member),
        .home = try directoryId(member, "agent-home"),
        .instructions = try directoryId(member, "instructions"),
        .projects = try directoryId(member, "projects"),
        .workspaces = try checkouts(member),
        .services = found.services,
        .running = running,
        .session_running = if (found.services.session) |id| try sessionRunning(docker, id) else false,
        .verifier = verifier,
        .storage = storage,
    };
}

fn sessionRunning(docker: Docker, id: []const u8) !bool {
    const status = try docker.query(&.{ "container", "inspect", "--format", "{{.State.Status}}", id });
    if (eql(u8, status, "running")) return true;
    if (eql(u8, status, "exited") or eql(u8, status, "created")) return false;
    return error.MemberChanged;
}

// With services gone and the exclusive deployment lease held, inspect
// the final store without listeners, peer connections or agent mounts.
fn verifyReleased(state: Config, docker: Docker, plan: Plan, image: []const u8) !void {
    const volume = try state.gpa.print("{s}_session-state", .{plan.project});
    for (plan.storage.present) |name| {
        if (!eql(u8, name, volume)) continue;
        const mount = try state.gpa.print("type=volume,src={s},dst=/session-state,volume-nocopy", .{volume});
        const result = docker.privateQuery(&.{ "run", "--rm", "--pull=never", "--network=none", "--read-only", "--cap-drop=ALL", "--security-opt=no-new-privileges", "--mount", mount, "--entrypoint=/runtime/libexec/rooms-session", image, "check-released", "/session-state" }) catch |err| switch (err) {
            error.DockerCommandFailed => return error.UnverifiedRelease,
            else => return err,
        };
        const status = std.mem.trim(u8, result, " \n\r");
        if (eql(u8, status, "rooms.pending.v1")) return error.PendingOperation;
        if (eql(u8, status, "rooms.departure.v1")) return error.UnknownDeparture;
        if (eql(u8, status, "rooms.held.v1")) return error.HeldAuthority;
        if (!eql(u8, status, "rooms.released.v1")) return error.UnverifiedRelease;
        return;
    }
    return error.UnverifiedRelease;
}

pub fn run(state: Config, docker: Docker, name: []const u8, generation: []const u8, confirm: ?[]const u8, verify_release: bool) !void {
    if (!members.validName(name) or eql(u8, name, "bot-admin") or generation.len != 64 or !members.isHex(generation)) return error.Usage;
    execute(state, docker, name, generation, confirm, verify_release) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => return err,
        error.MissingVerifier => return refused(state, "Update the selected Rooms image before removing bots. It cannot check the stopped session."),
        error.MissingStore => return refused(state, "No session volume. Restore the original store or review local-only removal with --remove if you accept losing remote access."),
        error.PendingOperation => return refused(state, "The stopped session has unfinished work. Restart it and have the original caller recover or release its pending results."),
        error.UnknownDeparture => return refused(state, "The stopped session lacks a departure acknowledgment. Check the room roster with its manager before considering local-only removal."),
        error.HeldAuthority => return refused(state, "The stopped session still holds room authority or issued access. Restart the original session and preview its release."),
        error.UnverifiedRelease => return refused(state, "Cannot verify the stopped session has no memberships or issued access. Its data was kept. Start the original session and review it again."),
        error.MemberChanged, error.VolumeChanged => return refused(state, "The member or its storage changed during removal. Inspect the bot and preview it again."),
        error.IncompleteRemoval => return refused(state, "Removal did not finish. The bot may already be offline. Preview this key again to see what remains."),
        error.BotBusy => return refused(state, "Wait for the bot to finish its work, then preview removal again."),
        error.BotUnavailable => return refused(state, "Check the bot's health. Rooms cannot verify that it is idle."),
        error.OrphanVolumes, error.DuplicateMember, error.ForeignContainer, error.InvalidBotProject => return refused(state, inventory.reason(err)),
        error.CustomMember => return refused(state, "Check the bot directory for unexpected files or linked Compose overrides. Move custom data out before removal."),
        error.MemberConfigurationChanged => return refused(state, "Check the bot's container mounts and the session's image and command against the selected Rooms deployment. Recreate mismatched containers before retrying."),
        error.Unremovable => return refused(state, try state.gpa.print("Rooms cannot empty a folder owned by another user. Check bots/{s} (or bots/.deleting-{s} after an interruption) for nonempty folders such as agent-home/.pi. Restore access to those folders before retrying.", .{ name, name })),
        error.TreeUnreadable => return refused(state, "Rooms cannot read the entire bot directory. Check read and search permissions on the host before retrying."),
        error.UnverifiedMount => return refused(state, "Rooms cannot verify the bot directory's mount. Check the host filesystem and nested mounts before retrying."),
        error.SharedVolume, error.ForeignVolume, error.ForeignMount => return refused(state, "Storage is shared or belongs to another project. Inspect the bot's mounts and Docker volumes."),
        else => return refused(state, try state.gpa.print("Could not finish removal of {s} ({s}). Check the project and Docker, then preview again.", .{ name, @errorName(err) })),
    };
}

fn execute(state: Config, docker: Docker, name: []const u8, generation: []const u8, confirm: ?[]const u8, verify_release: bool) !void {
    const gpa = state.gpa;
    var plan = try inspect(state, docker, name, generation, false, verify_release) orelse return reply(state, .{ .ok = true, .removed = name, .summary = try gpa.print("{s} is already absent.", .{name}) });
    const digest = try plan.digest(gpa);
    const token = confirm orelse {
        if (plan.verifier) |image| {
            if (plan.session_running) {
                const label = try docker.query(&.{ "image", "inspect", "--format", "{{index .Config.Labels \"org.glowcap.rooms.release-check\"}}", image });
                if (!eql(u8, label, "1")) return error.MissingVerifier;
            } else try verifyReleased(state, docker, plan, image);
        }
        const volumes = if (plan.storage.present.len == 0) "none" else try std.mem.join(gpa, ", ", plan.storage.present);
        var names: std.ArrayList([]const u8) = .empty;
        for (plan.workspaces) |checkout| try names.append(gpa, checkout.name);
        const edits = if (names.items.len == 0) "" else try gpa.print("\nDelete working copies and uncommitted edits in projects/: {s}", .{try std.mem.join(gpa, ", ", names.items)});
        const summary = try gpa.print("{s} {s}\nProject: {s}\nAgent container: {s}\nSession container: {s}\n" ++
            "Delete {s} including agent sign-in, local credentials and instructions.{s}\n" ++
            "Delete private volumes: {s}\nTransfer room management and review outstanding grants first. " ++
            "Local deletion leaves backups and remote memberships alone. {s}\nConfirm with --remove {s} --confirm {s}", .{
            if (plan.retired) "Finish removing" else "Stop and permanently remove",
            name,
            if (plan.project.len == 0) "already removed" else plan.project,
            plan.services.bot orelse "none",
            plan.services.session orelse "none",
            plan.directory,
            edits,
            volumes,
            if (plan.outstanding != null) "A departure is unconfirmed. Confirming discards its receipt and may leave the bot in the room. Retry --release first." else "Use --release first to leave rooms and revoke issued access.",
            name,
            digest,
        });
        // The session releases its grants with the agent stopped. Bind that
        // single transition now, before any authority is surrendered.
        var stopped = plan;
        stopped.running = false;
        const after_stop = try stopped.digest(gpa);
        return reply(state, .{ .ok = true, .summary = summary, .confirm = &digest, .afterStop = &after_stop, .removal = plan });
    };
    if (verify_release and plan.running) return error.MemberChanged;
    if (!eql(u8, token, &digest)) return refused(state, "The removal preview changed. Preview this bot again before confirming.");
    // A project name can resolve to new services after confirmation.
    // Only the full IDs covered by the digest may be stopped or removed.
    for ([_]?[]const u8{ plan.services.bot, plan.services.session }) |service| {
        const id = service orelse continue;
        try docker.quiet(&.{ "stop", "--time", "30", id }, 120);
        try docker.quiet(&.{ "rm", id }, 120);
    }
    const verified = try inspect(state, docker, name, generation, true, verify_release) orelse return error.MemberChanged;
    plan.services = .{};
    plan.session_running = false;
    plan.running = false;
    if (!eql(u8, &try plan.digest(gpa), &try verified.digest(gpa))) return error.MemberChanged;
    if (verified.verifier) |image| try verifyReleased(state, docker, verified, image);
    if (try verified.storage.remove(state, docker, name, plan.retired, plan.inode) != .deleted) return error.IncompleteRemoval;
    if (try inspect(state, docker, name, generation, true, verify_release) != null) return error.MemberChanged;
    return reply(state, .{ .ok = true, .removed = name, .summary = try gpa.print("Removed {s} and verified its local files and private volumes are gone.", .{name}) });
}
