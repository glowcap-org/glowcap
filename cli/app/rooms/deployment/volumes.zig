//! Compose's resolved mounts own the identity of deployment data. Never infer
//! destruction targets from a default name or a global volume-name prefix.
const std = @import("std");
const Docker = @import("docker.zig").Client;

pub const Inspected = struct {
    Name: []const u8,
    Driver: []const u8,
    CreatedAt: ?[]const u8 = null,
    Options: ?std.json.ArrayHashMap([]const u8) = null,
    /// Docker reports no labels, or an empty set, for a volume Compose did not create.
    Labels: ?struct {
        @"com.docker.compose.project": ?[]const u8 = null,
        @"com.docker.compose.volume": ?[]const u8 = null,
    } = null,

    /// A local volume that Compose created for `key` in `project`, with no options.
    pub fn belongsTo(self: Inspected, project: []const u8, key: []const u8) bool {
        const labels = self.Labels orelse return false;
        if (self.Options) |options| if (options.map.count() != 0) return false;
        return std.mem.eql(u8, self.Driver, "local") and
            std.mem.eql(u8, labels.@"com.docker.compose.project" orelse return false, project) and
            std.mem.eql(u8, labels.@"com.docker.compose.volume" orelse return false, key);
    }
};

pub const Kind = enum {
    session,
    directory,

    pub fn service(self: Kind) []const u8 {
        return switch (self) {
            .session => "session",
            .directory => "directory",
        };
    }

    pub fn target(self: Kind) []const u8 {
        return switch (self) {
            .session => "/session-state",
            .directory => "/state",
        };
    }
};

const Mount = struct { type: []const u8, source: ?[]const u8 = null, target: []const u8 };
const Attachment = struct {
    source: []const u8,
    target: ?[]const u8 = null,

    pub fn matches(self: Attachment, directory: []const u8, path: []const u8) bool {
        const name = self.target orelse self.source;
        if (std.mem.startsWith(u8, name, "/")) return std.mem.eql(u8, name, path);
        return std.mem.startsWith(u8, path, directory) and std.mem.eql(u8, name, path[directory.len..]);
    }
};
const Service = struct {
    volumes: []const Mount = &.{},
    secrets: []const Attachment = &.{},
    configs: []const Attachment = &.{},
};
const Volume = struct { name: []const u8, external: bool = false };
const Resource = struct {
    name: ?[]const u8 = null,
    file: ?[]const u8 = null,
    environment: ?[]const u8 = null,
    external: bool = false,
};

const Model = struct {
    services: std.json.ArrayHashMap(Service),
    volumes: std.json.ArrayHashMap(Volume) = .{},
    secrets: std.json.ArrayHashMap(Resource) = .{},
    configs: std.json.ArrayHashMap(Resource) = .{},
};

/// A private volume of one member: the service that mounts it, its mount
/// point, and its key in the member's Compose file.
pub const Private = struct { service: []const u8, target: []const u8, key: []const u8 };

/// The only named volumes a member holds. Deletion and backup both read it.
pub const member = [_]Private{
    .{ .service = "bot", .target = "/bot-state", .key = "bot-state" },
    .{ .service = "bot", .target = "/bot-state/home", .key = "bot-home" },
    .{ .service = "member-session", .target = "/session-state", .key = "session-state" },
};

/// The named volumes that Docker holds now, in the order given. Docker's name
/// filter matches substrings, so each listed line is compared exactly.
pub fn existing(docker: Docker, names: []const []const u8) ![]const []const u8 {
    if (names.len == 0) return names;
    var args: std.ArrayList([]const u8) = .empty;
    try args.appendSlice(docker.gpa, &.{ "volume", "ls", "--quiet" });
    for (names) |name| try args.appendSlice(docker.gpa, &.{ "--filter", try docker.gpa.print("name={s}", .{name}) });
    const listed = try docker.query(args.items);
    var found: std.ArrayList([]const u8) = .empty;
    for (names) |name| {
        var lines = std.mem.tokenizeScalar(u8, listed, '\n');
        while (lines.next()) |line| if (std.mem.eql(u8, line, name)) {
            try found.append(docker.gpa, name);
            break;
        };
    }
    return found.items;
}

pub const Selected = struct {
    docker: Docker,
    parsed: std.json.Parsed(Model),
    configuration: []const u8,

    pub fn load(docker: Docker) !Selected {
        return loadArgs(docker, try docker.composeArgs(&.{ "config", "--format", "json" }));
    }

    pub fn loadArgs(docker: Docker, args: []const []const u8) !Selected {
        const bytes = try docker.privateQuery(args);
        return .{ .docker = docker, .configuration = bytes, .parsed = try std.json.parseFromSlice(Model, docker.gpa, bytes, .{
            .allocate = .alloc_always,
            .ignore_unknown_fields = true,
        }) };
    }

    pub fn deinit(self: Selected) void {
        self.parsed.deinit();
    }

    /// Refuse a model that declares a named volume outside `allowed`, whose
    /// data no deletion would verify or remove.
    pub fn onlyVolumes(self: Selected, allowed: []const Private) !void {
        for (self.parsed.value.volumes.map.keys()) |key| {
            for (allowed) |slot| {
                if (std.mem.eql(u8, slot.key, key)) break;
            } else return error.UnsupportedDeploymentMount;
        }
    }

    pub fn mountName(self: Selected, service_name: []const u8, target: []const u8, destructive: bool) ![]const u8 {
        return (try self.resolve(service_name, target, destructive)).name;
    }

    pub const Resolved = struct { service: []const u8, key: []const u8, name: []const u8 };

    pub fn resolve(self: Selected, service_name: []const u8, target: []const u8, destructive: bool) !Resolved {
        const service = self.parsed.value.services.map.get(service_name) orelse return error.MissingDeploymentMount;
        var source: ?[]const u8 = null;
        for (service.volumes) |mount| {
            if (!std.mem.eql(u8, mount.target, target)) continue;
            if (source != null) return error.AmbiguousDeploymentMount;
            if (!std.mem.eql(u8, mount.type, "volume")) return error.UnsupportedDeploymentMount;
            source = mount.source orelse return error.MissingDeploymentMount;
        }
        const volume = self.parsed.value.volumes.map.get(source orelse return error.MissingDeploymentMount) orelse
            return error.MissingDeploymentVolume;
        if (destructive and volume.external) return error.ExternalDeploymentVolume;
        if (destructive) {
            var services = self.parsed.value.services.map.iterator();
            while (services.next()) |entry| {
                for (entry.value_ptr.volumes) |mount| {
                    if (std.mem.eql(u8, entry.key_ptr.*, service_name) and std.mem.eql(u8, mount.target, target)) continue;
                    if (!std.mem.eql(u8, mount.type, "volume")) continue;
                    const other = self.parsed.value.volumes.map.get(mount.source orelse continue) orelse continue;
                    if (std.mem.eql(u8, volume.name, other.name)) return error.AmbiguousDeploymentVolume;
                }
            }
        }
        if (volume.name.len == 0 or !std.ascii.isAlphanumeric(volume.name[0])) return error.InvalidDeploymentVolume;
        for (volume.name) |byte| {
            if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '-' and byte != '.') return error.InvalidDeploymentVolume;
        }
        return .{ .name = try self.docker.gpa.dupe(u8, volume.name), .key = source.?, .service = service_name };
    }
};
