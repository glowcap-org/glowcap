//! What `confirm CODE` does to a bot, from the checks before the stop through
//! the rename to the report. It also resumes a deletion that did not finish.
const std = @import("std");
const Config = @import("config.zig").Config;
const admin = @import("admin.zig");
const child = admin.child;
const deletion = @import("admin_delete.zig");
const members = @import("members.zig");
const operations = @import("admin_operations.zig");
const log = @import("../../../operability/log.zig");
const eql = std.mem.eql;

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

/// How the bot stood when the owner confirmed. A refusal after the stop opens
/// with what the bot is left as, and only a bot that ran is told how to run
/// again.
const Stood = enum { managed, archived };

/// The cause when the bot is no longer one the owner's confirmation covers,
/// or null while the permission holds.
fn lapse(state: Config, name: []const u8, project: []const u8) !?Lapse {
    const item = try operations.target(state, name) orelse return .unmanaged;
    const cause = lapseOf(item, project) orelse return null;
    if (cause == .unreadable) deletion.logUnreadable(state, name);
    return cause;
}

/// The cause when `item` is not one the owner's confirmation covers, or null
/// while the permission holds. This body owns the order of the causes.
fn lapseOf(item: operations.Target, project: []const u8) ?Lapse {
    if (item.deletion == .unreadable) return .unreadable;
    if (!eql(u8, project, item.project)) return .project_changed;
    return if (item.deletion == .granted) null else .ungranted;
}

/// What the owner reads when the permission lapsed after the bot stopped.
fn lapsedWords(state: Config, name: []const u8, stood: Stood, cause: Lapse) ![]const u8 {
    const gpa = state.gpa;
    return switch (cause) {
        .ungranted => afterStop(state, name, stood, ", but it no longer meets what permanent deletion requires, " ++ deletion.requires ++ ". I left the data in place."),
        .unreadable => afterStop(state, name, stood, ", but I can no longer read its files. I left the data in place. Ask the host operator to check their permissions."),
        .project_changed => afterStop(state, name, stood, ", but its project changed. I left the data in place."),
        // Out of management, the controller cannot say how an archived bot stands.
        .unmanaged => switch (stood) {
            .managed => afterStop(state, name, stood, try gpa.print(", but the host has taken {s} out of my management. I left the data in place.", .{name})),
            .archived => gpa.print("The host has taken {s} out of my management. I left the data in place.", .{name}),
        },
    };
}

/// What the owner reads when the permission lapsed before the bot stopped.
/// Nothing changed, and each cause names its own next step.
fn lapsedUntouched(gpa: std.mem.Allocator, name: []const u8, cause: Lapse) ![]const u8 {
    return switch (cause) {
        .ungranted => gpa.print("{s} no longer meets what permanent deletion requires, " ++ deletion.requires ++ ", so nothing changed. Send delete {s} again to check.", .{ name, name }),
        .unreadable => gpa.print("I can no longer read the files of {s}, so nothing changed. Ask the host operator to check their permissions.", .{name}),
        .project_changed => gpa.print("The project of {s} changed after you asked, so nothing changed. Send delete {s} again for a new code.", .{ name, name }),
        .unmanaged => gpa.print("The host has taken {s} out of my management, so nothing changed. Send list to check.", .{name}),
    };
}

/// What every request but `delete` answers for a retired name.
pub fn incomplete(state: Config, name: []const u8) ![]const u8 {
    const item = try operations.target(state, name) orelse return operations.unknown;
    return state.gpa.print("Deletion of {s} is incomplete. {s}", .{ name, try operations.finishWords(state.gpa, item, name) });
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
    const item = try operations.target(state, name) orelse return lapsedUntouched(state.gpa, name, .unmanaged);
    if (item.deletion == .unreadable) {
        deletion.logUnreadable(state, name);
        return operations.unreadableWords(state.gpa, item, name);
    }
    if (lapseOf(item, project)) |cause| return lapsedUntouched(state.gpa, name, cause);
    if (item.staged) return resumeErase(inbox, dm, name, project);
    const stood: Stood = if (item.access == .archived) .archived else .managed;
    const member = try child(state, name);
    defer member.dir.close(state.io);
    const initial = try operations.health(state, docker, member, name);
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
    switch (try operations.health(state, docker, member, name)) {
        .busy => return busyDeleting(state.gpa, name),
        .unavailable => return unverifiedIdle(state.gpa, name),
        .idle => if (initial == .stopped) return startedDuringCheck(state.gpa, name),
        .stopped => {},
    }
    if (try lapse(state, name, project)) |cause| return lapsedUntouched(state.gpa, name, cause);
    members.handle(state, docker, name, .down, &.{}, null, &.{}) catch |err| {
        if (err == error.Canceled or err == error.OutOfMemory or err == error.Busy) return err;
        log.err(state.io, "could not stop {s} before its deletion ({s})", .{ name, @errorName(err) });
        return state.gpa.print("I couldn't stop {s}, so I removed nothing. Send list to check it, then send delete {s} again. The host operator can check the deployment log.", .{ name, name });
    };
    const storage = deletion.Storage.verify(state, docker, member, project, true) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => |fatal| return fatal,
        else => |refused| {
            log.err(state.io, "cannot verify detached volumes for {s} ({s})", .{ name, @errorName(refused) });
            const words = deletion.refusal(refused);
            return afterStop(state, name, stood, try state.gpa.print(". {s} I left the data in place. {s}", .{ words.cause, try words.remedyFor(state.gpa, name) }));
        },
    };
    // The last read of the permission before the rename answers for the stop and the detached check.
    if (try lapse(state, name, project)) |cause| return lapsedWords(state, name, stood, cause);
    return conclude(inbox, name, project, storage, stood);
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

/// The reply to a refusal after the stop, which left the bot with its live
/// directory. `refusal` follows the opening. An archived bot is still
/// archived and needs no way to run again. Any other bot ends with the way
/// that works: `start` while the controller manages it, otherwise the host
/// operator. Out of management, the controller cannot say how an archived
/// bot stands, so it says how the bot stood and that the host took it.
fn afterStop(state: Config, name: []const u8, stood: Stood, refusal: []const u8) ![]const u8 {
    const gpa = state.gpa;
    const managed = try operations.target(state, name) != null;
    return switch (stood) {
        .archived => if (managed)
            gpa.print("The bot is still archived{s}", .{refusal})
        else
            gpa.print("The bot was archived when you asked{s} The host has since taken it out of my management.", .{refusal}),
        .managed => if (managed)
            gpa.print("The bot stopped{s} Send start {s} to run it again.", .{ refusal, name })
        else
            gpa.print("The bot stopped{s} Ask the host operator to start it again.", .{refusal}),
    };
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
            return state.gpa.print("Deletion of {s} is still incomplete. Docker holds {s}, and the retired directory does not record its project, so I can't tell whether they are this bot's and I removed nothing. The host operator can {s}", .{ name, try joined(state.gpa, held), members.delete_on_host });
        },
    };
    return conclude(inbox, name, project, storage, null);
}

/// `stood` is null when this finishes an earlier deletion. That bot's folder
/// is already retired, so no reply offers to start it or calls it archived.
fn conclude(inbox: admin.Inbox, name: []const u8, project: []const u8, storage: deletion.Storage, stood: ?Stood) ![]const u8 {
    const state = inbox.state;
    const resumed = stood == null;
    const finish = storage.remove(state, inbox.docker, name, resumed) catch |err| {
        if (err == error.Canceled) return err;
        log.err(state.io, "deleting {s} failed ({s})", .{ name, @errorName(err) });
        const unfinished = "Deletion did not finish. Send list to check {s}. If it says deletion incomplete, send delete {s} to finish it.";
        return switch (stood orelse return state.gpa.print(unfinished, .{ name, name })) {
            .managed => state.gpa.print(unfinished ++ " If it says stopped, send start {s} to run it again.", .{ name, name, name }),
            .archived => state.gpa.print(unfinished ++ " If it still says archived, nothing was removed.", .{ name, name }),
        };
    };
    switch (finish) {
        // Only a first attempt renames the folder, so it always has a standing.
        .not_retired => return afterStop(state, name, stood.?, ", but its folder on the host could not be retired, so nothing was removed. Ask the host operator to check the bots folder."),
        .deleted => {
            if (project.len == 0) log.info(state.io, "permanently deleted {s}", .{name}) else log.info(state.io, "permanently deleted {s} (project {s})", .{ name, project });
            inbox.history.archived(name);
            return state.gpa.print("Permanently deleted {s} and its local data. Backups and other people’s message history are unchanged.", .{name});
        },
        .incomplete => |left| {
            const volumes = try joined(state.gpa, left);
            const retry = try operations.sendDelete(state.gpa, name);
            if (resumed) return state.gpa.print("Deletion of {s} is still incomplete. Docker may still hold {s}. {s} If it keeps failing, the host operator can read Docker’s error in the controller’s log or {s}", .{ name, volumes, retry, members.delete_on_host });
            return state.gpa.print("Deletion of {s} is incomplete. Docker may still hold {s}. {s}", .{ name, volumes, retry });
        },
        .directory_remains => return state.gpa.print("{s}’s volumes are deleted, but I couldn't remove its folder bots/{s} on the host. Ask the host operator to remove that folder. Send delete {s} to try again.", .{ name, try members.stagedName(state.gpa, name), name }),
    }
}
