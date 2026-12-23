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

const Mount = struct {
    type: []const u8,
    source: ?[]const u8 = null,
    target: []const u8,
    volume: ?struct { subpath: ?[]const u8 = null } = null,
};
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
            if (mount.volume) |options| if (options.subpath) |path| if (path.len != 0) return error.UnsupportedDeploymentMount;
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

pub const DockerMount = struct { Type: []const u8, Destination: []const u8, Name: ?[]const u8 = null, Source: []const u8 };

/// Review what is running, including the session that supplies both the
/// workspace link and the local grant socket used during departure.
pub fn verifyMember(model: Selected, service: []const u8, container: []const u8, release_image: ?[]const u8) !void {
    const format =
        \\{"mounts":{{json .Mounts}},"specs":{{json .HostConfig.Mounts}},"tmpfs":{{json .HostConfig.Tmpfs}},
        \\"image":{{json .Image}},"path":{{json .Path}},"args":{{json .Args}}}
    ;
    const data = try model.docker.privateQuery(&.{ "container", "inspect", "--format", format, container });
    const actual = try std.json.parseFromSlice(struct {
        mounts: []const DockerMount,
        specs: ?[]const struct { Target: []const u8, VolumeOptions: ?struct { Subpath: ?[]const u8 = null } = null },
        tmpfs: ?std.json.ArrayHashMap([]const u8),
        image: []const u8,
        path: []const u8,
        args: ?[]const []const u8,
    }, model.docker.gpa, data, .{ .ignore_unknown_fields = true });
    defer actual.deinit();
    const live = actual.value;
    try verifyMounts(model, service, live.mounts);
    if (!std.mem.eql(u8, service, "member-session")) return;
    // Local-only recovery still checks every mount, but never calls the
    // session or relies on its executable to prove a departure.
    if (release_image) |image| {
        const expected = [_][]const u8{ "apps", "rooms", "session", "serve", "--dir=/session-state", "--readiness-file=/run/rooms-session/use.sturdyref" };
        const args = live.args orelse return error.DeploymentMountChanged;
        if (!std.mem.eql(u8, image, live.image) or !std.mem.eql(u8, live.path, "/runtime/bin/glowcap") or args.len != expected.len) return error.DeploymentMountChanged;
        for (args, expected) |arg, want| if (!std.mem.eql(u8, arg, want)) return error.DeploymentMountChanged;
    }
    // Only release relies on the stock executable and readiness path.
    // Neither mode may accept a mount that hides part of the store.
    const tmpfs = live.tmpfs orelse return error.DeploymentMountChanged;
    if (tmpfs.map.count() != 1 or !tmpfs.map.contains("/run/rooms-session")) return error.DeploymentMountChanged;
    for (live.mounts) |mount| {
        if (std.mem.eql(u8, mount.Destination, "/session-state")) continue;
        if (release_image == null and std.mem.eql(u8, mount.Type, "bind") and !std.mem.startsWith(u8, mount.Destination, "/session-state/")) continue;
        if (std.mem.eql(u8, mount.Type, "tmpfs") and std.mem.eql(u8, mount.Destination, "/run/rooms-session")) continue;
        return error.DeploymentMountChanged;
    }
    for (live.specs orelse &.{}) |spec| {
        if (spec.VolumeOptions) |options| if (options.Subpath) |path| if (path.len != 0) return error.DeploymentMountChanged;
    }
}

pub fn verifyMounts(selected: Selected, service_name: []const u8, actual: []const DockerMount) !void {
    const service = selected.parsed.value.services.map.get(service_name) orelse return error.UnconfiguredDeploymentService;
    for (service.volumes) |mount| {
        if (std.mem.eql(u8, mount.type, "tmpfs")) continue;
        const source = mount.source orelse return error.MissingDeploymentMount;
        const location = if (std.mem.eql(u8, mount.type, "volume")) blk: {
            const volume = selected.parsed.value.volumes.map.get(source) orelse return error.MissingDeploymentVolume;
            break :blk volume.name;
        } else source;
        for (actual) |attached| {
            if (!std.mem.eql(u8, mount.target, attached.Destination)) continue;
            const current = if (std.mem.eql(u8, attached.Type, "volume")) attached.Name orelse return error.MissingDeploymentVolume else attached.Source;
            if (!std.mem.eql(u8, mount.type, attached.Type) or !std.mem.eql(u8, location, current)) return error.DeploymentMountChanged;
            break;
        } else return error.DeploymentMountChanged;
    }
    try verifyResources(service.secrets, selected.parsed.value.secrets, "/run/secrets/", actual);
    try verifyResources(service.configs, selected.parsed.value.configs, "/", actual);
    for (actual) |attached| {
        if (std.mem.eql(u8, attached.Type, "tmpfs")) continue;
        const path = attached.Destination;
        // Compose also attaches its declared file-backed secrets and configs.
        for (service.volumes) |mount| {
            if (std.mem.eql(u8, mount.target, path)) break;
        } else if (!hasAttachment(service.secrets, "/run/secrets/", path) and !hasAttachment(service.configs, "/", path)) return error.UnconfiguredDeploymentMount;
    }
}

fn verifyResources(attachments: anytype, definitions: anytype, directory: []const u8, actual: []const DockerMount) !void {
    for (attachments) |attachment| {
        const resource = definitions.map.get(attachment.source) orelse return error.MissingDeploymentResource;
        const file = resource.file orelse continue;
        for (actual) |mount| {
            if (!attachment.matches(directory, mount.Destination)) continue;
            if (!std.mem.eql(u8, mount.Type, "bind") or !std.mem.eql(u8, mount.Source, file)) return error.DeploymentMountChanged;
            break;
        } else return error.DeploymentMountChanged;
    }
}

fn hasAttachment(attachments: anytype, directory: []const u8, path: []const u8) bool {
    for (attachments) |attachment| if (attachment.matches(directory, path)) return true;
    return false;
}
