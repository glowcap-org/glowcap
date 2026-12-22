//! The host can select one retained project or one whole backup directory.
//! Only a host selecting an exact archive can retire one. There is no lookup
//! by bot key, and a reset receipt owns the directory until rebuild finishes.
const std = @import("std");
const config = @import("config.zig");
const Config = config.Config;
const members = @import("members.zig");
const deletion = @import("deletion.zig");
const tree = @import("private_tree.zig");
const log = @import("../../../operability/log.zig");
const Parsed = @import("../../../cmd/types.zig").Parsed;
const stdout = @import("../../../argv.zig").writeStdout;
const Sha256 = std.crypto.hash.sha2.Sha256;

fn valid(project: []const u8) bool {
    if (!std.mem.startsWith(u8, project, members.project_prefix)) return false;
    const key = project[members.project_prefix.len..];
    if (key.len <= 33) return false;
    const end = key.len - 33;
    return key[end] == '-' and members.validName(key[0..end]) and members.isHex(key[end + 1 ..]);
}

fn known(name: []const u8, kind: std.Io.File.Kind) bool {
    const files = [_][]const u8{ "lock", "release.json", "bot.env", "session-nick", "workspace.compose.yml", "compose.override.yml" };
    const dirs = [_][]const u8{ "agent-home", "instructions", "projects" };
    const names: []const []const u8 = if (kind == .directory) &dirs else &files;
    for (names) |candidate| if (std.mem.eql(u8, name, candidate)) return true;
    return false;
}

const eql = std.mem.eql;
const Dir = std.Io.Dir;

const Backup = struct {
    mounts: bool = false,
    config_file: bool = false,
    volumes: bool = false,

    fn note(self: *Backup, path: []const u8, kind: std.Io.File.Kind) !void {
        if (kind == .directory and eql(u8, path, "volumes")) {
            self.volumes = true;
            return;
        }
        if (kind != .file) return error.UnsafeArchiveEntry;
        if (eql(u8, path, "mounts")) self.mounts = true else if (eql(u8, path, "config.tgz")) self.config_file = true else if (std.mem.startsWith(u8, path, "volumes/") and std.mem.endsWith(u8, path, ".tgz") and path.len > 12) {
            const name = path[8 .. path.len - 4];
            if (!std.ascii.isAlphanumeric(name[0])) return error.UnsafeArchiveEntry;
            for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return error.UnsafeArchiveEntry;
        } else return error.UnsafeArchiveEntry;
    }
};

const Review = struct {
    backup: ?Backup,
    io: std.Io,
    hash: Sha256 = Sha256.init(.{}),
    files: u64 = 0,
    bytes: u64 = 0,

    // The preview tracks metadata, never the contents of credentials or code.
    pub fn record(self: *Review, entry: anytype) !void {
        if (self.backup) |*b| {
            _ = try tree.trustedMount(entry.dir, entry.basename);
            try b.note(entry.path, entry.kind);
        } else if (entry.path.len == entry.basename.len and !known(entry.basename, entry.kind)) return error.UnsafeArchiveEntry;
        const stat = try entry.dir.statFile(self.io, entry.basename, .{ .follow_symlinks = false });
        if (stat.kind != entry.kind or (stat.kind == .file and stat.nlink != 1)) return error.UnsafeArchiveEntry;
        self.hash.update(entry.path);
        self.hash.update("\x00");
        self.hash.update(std.mem.asBytes(&stat.inode));
        const changed: i128 = stat.ctime.nanoseconds;
        self.hash.update(std.mem.asBytes(&changed));
        self.hash.update(std.mem.asBytes(&stat.size));
        if (stat.kind == .file) {
            self.files += 1;
            self.bytes = try std.math.add(u64, self.bytes, stat.size);
        }
    }

    fn digest(self: Review, staged: bool) [64]u8 {
        var h = self.hash;
        h.update(if (staged) "finish" else "begin");
        var result: [32]u8 = undefined;
        h.final(&result);
        return std.fmt.bytesToHex(result, .lower);
    }
};

// Walk from the filesystem root one directory at a time. A link in any
// component must fail before a preview can name the target.
fn external(state: Config, path: []const u8) !Config {
    const prefix = "rooms-backup.";
    const name = Dir.path.basename(path);
    if (std.mem.find(u8, path, "//") != null or !Dir.path.isAbsolute(path) or name.len != prefix.len + 8 or !std.mem.startsWith(u8, name, prefix)) return error.InvalidBackupPath;
    for (name[prefix.len..]) |c| if (!std.ascii.isAlphanumeric(c)) return error.InvalidBackupPath;
    for (path) |c| if (std.ascii.isControl(c)) return error.InvalidBackupPath;
    const parent = Dir.path.dirname(path) orelse return error.InvalidBackupPath;
    if (!eql(u8, path, try Dir.path.join(state.gpa, &.{ parent, name }))) return error.InvalidBackupPath;
    var out = state;
    out.path = parent;
    out.dir = try Dir.openDirAbsolute(state.io, "/", .{});
    errdefer out.dir.close(state.io);
    var parts = std.mem.tokenizeScalar(u8, parent, '/');
    while (parts.next()) |part| {
        if (eql(u8, part, ".") or eql(u8, part, "..")) return error.InvalidBackupPath;
        const next = try out.dir.openDir(state.io, part, .{ .follow_symlinks = false });
        out.dir.close(state.io);
        out.dir = next;
    }
    _ = try verifyParent(state, out);
    return out;
}

fn verifyParent(state: Config, root: Config) !u64 {
    var actual: [Dir.max_path_bytes]u8 = undefined;
    var deployment: [Dir.max_path_bytes]u8 = undefined;
    const base = deployment[0..try state.dir.realPath(state.io, &deployment)];
    const parent = actual[0..try root.dir.realPath(root.io, &actual)];
    if (!eql(u8, parent, root.path)) return error.InvalidBackupPath;
    if (std.mem.startsWith(u8, parent, base) and (base.len == 1 or parent.len == base.len or parent[base.len] == '/')) return error.InvalidBackupPath;
    return tree.trustedMount(root.dir, ".");
}

fn inspect(state: Config, root: Config, selection: []const u8, entry: []const u8, backup: bool, staged: bool) !Review {
    const dir = try root.dir.openDir(root.io, entry, .{ .follow_symlinks = false });
    defer dir.close(root.io);
    var copy = root;
    copy.dir = dir;
    copy.path = try Dir.path.join(root.gpa, &.{ root.path, entry });
    var review: Review = .{ .io = root.io, .backup = if (backup) .{} else null };
    review.hash.update(if (backup) "rooms-backup-v1" else "rooms-retained-v1");
    review.hash.update(root.path);
    review.hash.update("\x00");
    review.hash.update(selection);
    const stat = try dir.statFile(root.io, ".", .{});
    review.hash.update(std.mem.asBytes(&stat.inode));
    if (backup) {
        const mount = try verifyParent(state, root);
        if (try tree.trustedMount(dir, ".") != mount) return error.ForeignMount;
        const parent = try root.dir.statFile(root.io, ".", .{});
        review.hash.update(std.mem.asBytes(&parent.inode));
        review.hash.update(std.mem.asBytes(&mount));
        try tree.retained(root, copy, ".", &review);
        const b = review.backup.?;
        if (!staged and !(b.config_file and b.volumes and b.mounts)) return error.IncompleteBackup;
    } else try tree.retained(state, copy, "retained", &review);
    return review;
}

fn reply(state: Config, json: bool, result: anytype) !void {
    if (json) return stdout(state.io, try std.json.Stringify.valueAlloc(state.gpa, result, .{}));
    try stdout(state.io, try state.gpa.print("{s}\n", .{result.summary}));
}

pub fn run(state: Config, parsed: *Parsed) !void {
    const backup = parsed.flagString("backup");
    const project = parsed.flagString("project");
    if ((project == null) == (backup == null)) {
        log.err(state.io, "select exactly one --project or --backup", .{});
        return error.Usage;
    }
    const selection = project orelse backup.?;
    if (project != null and !valid(selection)) {
        log.err(state.io, "select one retained directory by its full Compose project ID with --project", .{});
        return error.Usage;
    }
    if (try state.exists(config.rebuilding)) {
        log.err(state.io, "finish the reset with configure --apply before erasing retained files", .{});
        return error.ResetInProgress;
    }
    const json = parsed.flagBool("json");
    const name = Dir.path.basename(selection);
    const stage = try members.stagedName(state.gpa, name);
    var root = state;
    if (backup != null) {
        root = external(state, selection) catch |err| {
            log.err(state.io, "use a private, unlinked parent outside this deployment and an absolute rooms-backup.XXXXXXXX path", .{});
            return err;
        };
    } else {
        root.path = try Dir.path.join(state.gpa, &.{ state.path, "retained" });
        root.dir = try state.dir.openDir(state.io, "retained", .{ .follow_symlinks = false });
    }
    defer root.dir.close(state.io);
    const staged = try deletion.kind(root, stage) != null;
    const active = try deletion.kind(root, name) != null;
    if (staged and active) return error.DuplicateArchive;
    if (!staged and !active) return reply(state, json, .{ .ok = true, .summary = try state.gpa.print("No copy of {s} remains.", .{selection}) });
    const entry = if (staged) stage else name;
    const path = try Dir.path.join(state.gpa, &.{ root.path, entry });
    const review = inspect(state, root, selection, entry, backup != null, staged) catch |err| {
        log.err(state.io, "inspect {s} for unsafe permissions, missing files, links, additional files or mount points before retrying ({s})", .{ path, @errorName(err) });
        return err;
    };
    const digest = review.digest(staged);
    const flag = if (backup != null) "--backup" else "--project";
    const confirm = parsed.flagString("confirm") orelse {
        const warning = if (backup != null) "All sessions, keys, messages and bot data in this backup will be lost." else "This erases all remaining files, including edits and saved sign-ins.";
        const summary = try state.gpa.print("{s} {s} ({d} files, {d} bytes). {s} Live bots and Docker volumes are unchanged.\nRepeat retire-copy {s} with the same selection and --confirm {s}", .{ if (staged) "Finish deleting" else "Permanently delete", path, review.files, review.bytes, warning, flag, digest });
        return reply(state, json, .{ .ok = true, .project = project, .backup = backup, .staged = staged, .files = review.files, .bytes = review.bytes, .confirm = &digest, .summary = summary });
    };
    if (!eql(u8, confirm, &digest)) {
        log.err(state.io, "copy changed. Preview it again before confirming", .{});
        return error.ArchiveChanged;
    }
    errdefer log.err(state.io, "check the remaining files with retire-copy {s} before retrying", .{flag});
    if (!staged) try root.dir.renamePreserve(name, root.dir, stage, state.io);
    try root.syncDirectory(".");
    const current = try inspect(state, root, selection, stage, backup != null, staged);
    if (!eql(u8, &digest, &current.digest(staged))) return error.ArchiveChanged;
    if (backup != null) _ = try verifyParent(state, root);
    try deletion.removeStage(state.gpa, state.io, root.dir, stage);
    try root.syncDirectory(".");
    try reply(state, json, .{ .ok = true, .removed = selection, .summary = try state.gpa.print("Deleted {s}.", .{path}) });
}
