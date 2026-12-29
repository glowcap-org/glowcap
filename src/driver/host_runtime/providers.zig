//! Host construction and transactional provider-registry admission.

const std = @import("std");
const crypto = @import("crypto");
const model = @import("model");
const net = @import("net");
const driver_core = @import("driver_core");

const contract = @import("contract.zig");
const descriptor_wait = @import("descriptor_wait.zig");
const provider_package = @import("provider_package.zig");
const runtime_transports = @import("transports.zig");
const runtime = @import("../host_runtime.zig");
const HostRuntime = runtime.HostRuntime;
const Internal = runtime.Internal;
const Error = driver_core.Error;

pub fn providerFor(self: *const HostRuntime, transport: []const u8) ?provider_package.Selected {
    for (self.providers.items) |provider|
        if (std.mem.eql(u8, provider.transport, transport)) return provider;
    return null;
}

pub fn mintRuntimeId(next: *usize) !usize {
    const id = next.*;
    if (id == 0 or id == std.math.maxInt(usize)) return error.IdentifierExhausted;
    next.* = id + 1;
    return id;
}

pub fn hasTransport(self: *const HostRuntime, transport: []const u8) bool {
    return providerFor(self, transport) != null;
}

pub fn transportName(self: *const HostRuntime, transport: []const u8) ?[]const u8 {
    return (providerFor(self, transport) orelse return null).transport;
}

/// Construct the runtime over the transports one value names.
pub fn init(
    unlimited: std.mem.Allocator,
    io: std.Io,
    transports: runtime_transports.Transports,
    identity: driver_core.Identity,
    opts: HostRuntime.Options,
) !HostRuntime {
    // One limit covers the Host and the runtime around it: its wires, the
    // input they park, and the transports it builds.
    const allocator = if (opts.memory) |memory| memory.allocator() else unlimited;
    if (opts.frame_cap == 0 or opts.wire_buffer_bytes == 0 or opts.max_pending_opens == 0)
        return Error.InvalidBufferConfiguration;
    const max_pending_redeem_dials = try opts.redeemDialShare();
    if (opts.busy_poll_ns > HostRuntime.max_busy_poll_ns) return Error.BusyPollWindowTooLong;
    // The Host keeps its own copies, so these stack copies are wiped as
    // `init` returns.
    var seed: [crypto.seed_bytes]u8 = undefined;
    defer std.crypto.secureZero(u8, &seed);
    switch (identity) {
        .keyed => |secret| seed = secret.seed(),
        .ephemeral => io.randomSecure(&seed) catch return Error.HandshakeEntropyFailed,
    }
    // Session signing roots belong at this I/O entropy boundary; the sans-io
    // core draws none and a restarted Host must not recreate handoff names.
    var session_root: [crypto.seed_bytes]u8 = undefined;
    defer std.crypto.secureZero(u8, &session_root);
    io.randomSecure(&session_root) catch return Error.HandshakeEntropyFailed;
    var core_opts = driver_core.Host.Options{
        .codec = opts.codec,
        .captp_version = opts.captp_version,
        .features = opts.features,
        .thread_policy = @import("../mod.zig").checked_threads,
    };
    core_opts.limits.max_frame_bytes = opts.frame_cap;
    const core = try allocator.create(driver_core.Host);
    {
        // Only a refused Host frees the allocation here: once `result` holds
        // it, `result.deinit` destroys it.
        errdefer allocator.destroy(core);
        core.* = if (opts.memory) |memory|
            try driver_core.Host.initLimited(memory, seed, session_root, core_opts)
        else
            try driver_core.Host.init(allocator, seed, session_root, core_opts);
    }
    var result = HostRuntime{
        .allocator = allocator,
        .io = io,
        .core = core,
        .opts = opts,
        .max_pending_redeem_dials = max_pending_redeem_dials,
        .drive = .blocking,
    };
    errdefer result.deinit();
    // The drive is chosen inside the teardown's scope: a stepped face that
    // cannot open its readiness set fails construction whole.
    result.drive = try HostRuntime.Drive.init(opts.drive);
    // Installation admits residents, so the zero-resident reserve comes first.
    try reserveWaitScratch(&result, 0);
    try runtime_transports.install(&result, transports);
    return result;
}

pub fn initWithCore(
    unlimited: std.mem.Allocator,
    io: std.Io,
    core: *driver_core.Host,
    transports: runtime_transports.Transports,
    adoption: HostRuntime.AdoptionOptions,
) !HostRuntime {
    // A Host made under a memory limit shares it with the runtime that
    // adopts it, as `init` does.
    const allocator = if (core.memory) |memory| memory.allocator() else unlimited;
    const opts = HostRuntime.Options{
        .frame_cap = core.opts.limits.max_frame_bytes,
        .wire_buffer_bytes = adoption.wire_buffer_bytes,
        .max_pending_opens = adoption.max_pending_opens,
        .max_pending_redeem_dials = adoption.max_pending_redeem_dials,
        .codec = core.opts.codec,
        .captp_version = core.opts.captp_version,
        .features = core.opts.features,
        .handshake = adoption.handshake,
        .listener_setup = adoption.listener_setup,
        .settle = adoption.settle,
        .unhandled_failure = adoption.unhandled_failure,
        .busy_poll_ns = adoption.busy_poll_ns,
    };
    if (opts.frame_cap == 0 or opts.wire_buffer_bytes == 0 or opts.max_pending_opens == 0)
        return Error.InvalidBufferConfiguration;
    const max_pending_redeem_dials = try opts.redeemDialShare();
    if (opts.busy_poll_ns > HostRuntime.max_busy_poll_ns) return Error.BusyPollWindowTooLong;
    try core.checkRuntimeAdoption();
    var result = HostRuntime{
        .allocator = allocator,
        .io = io,
        .core = core,
        .opts = opts,
        .max_pending_redeem_dials = max_pending_redeem_dials,
        .drive = .blocking,
        .owns_core = false,
    };
    errdefer result.deinitAfterFailedAdoption();
    result.drive = try HostRuntime.Drive.init(adoption.drive);
    // Installation admits residents, so the zero-resident reserve comes first.
    try reserveWaitScratch(&result, 0);
    try runtime_transports.install(&result, transports);
    return result;
}

pub fn addResident(self: *HostRuntime, profile: model.transport.Metadata, resident: net.MultiplexedResident) !usize {
    var index: [1]usize = undefined;
    try addProviders(self, &.{.{ .profile = profile, .resident = resident }}, &index);
    return index[0];
}

/// Mark the profiles of a candidate package that no installed package serves,
/// and return how many there are. A profile that one already serves stays with
/// it when both come from the same provider implementation with the same
/// profile shape and configuration, so two packages from one provider compose
/// in either order. Any other overlap is
/// `ProviderConfigurationConflict`, and a profile a resident outside any
/// package serves is `TransportAlreadyRegistered`. A package that names no
/// profile, or one profile twice, is `InvalidProviderPackage`. This installs
/// nothing, so a caller builds provider state for the unserved profiles alone.
pub fn unservedProfiles(
    self: *HostRuntime,
    profiles: []const model.transport.Metadata,
    owner: HostRuntime.ProviderOwner,
    unserved: []bool,
) !usize {
    if (profiles.len == 0 or unserved.len != profiles.len) return error.InvalidProviderPackage;
    var count: usize = 0;
    for (profiles, unserved, 0..) |raw, *mark, i| {
        const profile = try contract.canonicalProviderProfile(raw);
        for (profiles[0..i]) |prior|
            if (std.mem.eql(u8, prior.symbol, profile.symbol)) return error.InvalidProviderPackage;
        mark.* = for (self.provider_packages.items) |installed| {
            const served = installed.profileNamed(profile.symbol) orelse continue;
            if (!served.eql(profile)) return error.ProviderConfigurationConflict;
            // Only one implementation can read both owners' contexts.
            if (installed.owner.same_configuration != owner.same_configuration)
                return error.ProviderConfigurationConflict;
            if (!try installed.owner.same_configuration(installed.owner.ctx, owner.ctx))
                return error.ProviderConfigurationConflict;
            break false;
        } else if (self.hasTransport(profile.symbol))
            return error.TransportAlreadyRegistered
        else
            true;
        count += @intFromBool(mark.*);
    }
    return count;
}

/// Install a provider package and take its owner. Every profile must be
/// unserved: `unservedProfiles` is how a caller composes with what is
/// installed. Validation and capacity come first, so a refusal installs
/// nothing.
pub fn addProviderPackage(self: *HostRuntime, package: HostRuntime.ProviderPackage) !void {
    try Internal.admitApplicationOperation(self);
    const count = package.registrations.len;
    if (count == 0) return error.InvalidProviderPackage;
    const indices = try self.allocator.alloc(usize, count);
    defer self.allocator.free(indices);
    const profiles = try self.allocator.alloc(model.transport.Metadata, count);
    errdefer self.allocator.free(profiles);
    for (package.registrations, profiles) |registration, *profile|
        profile.* = try contract.canonicalProviderProfile(registration.profile);
    try self.provider_packages.ensureUnusedCapacity(self.allocator, 1);
    const lent = self.residents.items.len;
    try addProvidersAfterAdmission(self, package.registrations, indices);
    // The package's release would join the residents it brought, so the
    // close ends them first. One the caller lent before stays the caller's.
    for (indices) |index| {
        const registered = &self.residents.items[index];
        if (index >= lent and registered.resident.vtable.shutdown != null) registered.shutdown = .owed;
    }
    // The installed row borrows the runtime's own copy of each name.
    for (profiles) |*profile| profile.symbol = self.transportName(profile.symbol).?;
    self.provider_packages.appendAssumeCapacity(.{ .profiles = profiles, .owner = package.owner });
}

pub fn addProviders(self: *HostRuntime, registrations: []const HostRuntime.ProviderRegistration, indices: []usize) !void {
    try Internal.admitApplicationOperation(self);
    try addProvidersAfterAdmission(self, registrations, indices);
}

/// Rows the two wait paths add beyond one per resident: the mailbox wake and
/// the stepped ready set's wake.
pub const wait_signal_rows = 2;

/// Reserve the descriptor rows of the descriptor-poll wait
/// (`pump.waitAnySource`) and the terminal signal wait
/// (`step.waitForTerminalSignal`) for `residents` distinct residents. This is
/// the only derivation of that capacity: both waits append with assumed
/// capacity and so never allocate. Total capacity, not unused capacity, keeps a
/// repeat call free, and the arrays grow with the list's ordinary amortized
/// step, so retained capacity exceeds the logical rows. It also reserves the
/// stepped face's readiness query rows (`descriptor_wait.reserveQuery`) for the
/// same residents. A refusal leaves any capacity already grown in place and
/// publishes nothing. The parking branch of the wait is outside this reserve.
fn reserveWaitScratch(self: *HostRuntime, residents: usize) !void {
    const rows = residents + wait_signal_rows;
    try self.poll_scratch.ensureTotalCapacity(self.allocator, rows);
    try self.extra_fd_scratch.ensureTotalCapacity(self.allocator, rows);
    try descriptor_wait.reserveQuery(self, residents, self.listener_fds.items.len);
}

fn addProvidersAfterAdmission(self: *HostRuntime, registrations: []const HostRuntime.ProviderRegistration, indices: []usize) !void {
    if (registrations.len == 0 or indices.len != registrations.len) return error.InvalidProviderPackage;
    const Prepared = struct {
        profile: model.transport.Metadata,
        source: union(enum) { resident: usize, new_resident: struct { index: usize, readiness_fd: i32 } },
        fn residentIndex(plan: @This()) usize {
            return switch (plan.source) {
                .resident => |index| index,
                .new_resident => |value| value.index,
            };
        }
    };
    const prepared = try self.allocator.alloc(Prepared, registrations.len);
    defer self.allocator.free(prepared);
    const profiles = try self.allocator.alloc(model.transport.Metadata, registrations.len);
    defer self.allocator.free(profiles);
    var new_resident_count: usize = 0;
    for (registrations, prepared, 0..) |registration, *plan, i| {
        const profile = try contract.canonicalProviderProfile(registration.profile);
        if (self.hasTransport(profile.symbol)) return error.TransportAlreadyRegistered;
        for (prepared[0..i]) |prior|
            if (std.mem.eql(u8, prior.profile.symbol, profile.symbol)) return error.InvalidProviderPackage;
        var index: ?usize = null;
        for (self.residents.items, 0..) |existing, existing_index| if (existing.resident.eql(registration.resident)) {
            index = existing_index;
            break;
        };
        if (index == null) for (registrations[0..i], 0..) |prior, prior_index| {
            if (prior.resident.eql(registration.resident)) {
                index = prepared[prior_index].residentIndex();
                break;
            }
        };
        if (index) |existing_index| {
            plan.* = .{ .profile = profile, .source = .{ .resident = existing_index } };
            continue;
        }
        const readiness_fd = registration.resident.readinessFd();
        if (readiness_fd < 0) return error.ReadinessUnavailable;
        // A resident's wait on this descriptor can outlive a killed process, and
        // a wait on a listening socket would keep its port bound with it.
        if (net.socket.isListening(readiness_fd)) return error.ReadinessDescriptorListening;
        if (Internal.descriptorInUse(self, readiness_fd)) return error.ReadinessDescriptorConflict;
        for (prepared[0..i]) |prior| switch (prior.source) {
            .new_resident => |value| if (value.readiness_fd == readiness_fd)
                return error.ReadinessDescriptorConflict,
            else => {},
        };
        const new_index = self.residents.items.len + new_resident_count;
        new_resident_count += 1;
        plan.* = .{ .profile = profile, .source = .{ .new_resident = .{
            .index = new_index,
            .readiness_fd = readiness_fd,
        } } };
    }
    for (prepared, profiles) |plan, *profile| profile.* = plan.profile;
    const canonical = try self.allocator.alloc([]const u8, registrations.len);
    defer self.allocator.free(canonical);
    const readiness_fds = try self.allocator.alloc(i32, new_resident_count);
    defer self.allocator.free(readiness_fds);
    try self.providers.ensureUnusedCapacity(self.allocator, registrations.len);
    try self.residents.ensureUnusedCapacity(self.allocator, new_resident_count);
    try reserveWaitScratch(self, self.residents.items.len + new_resident_count);
    var readiness_added: usize = 0;
    errdefer for (readiness_fds[0..readiness_added]) |fd| Internal.removeReadyFd(self, fd);
    switch (self.drive) {
        .blocking => {},
        .stepped => |*stepped| for (prepared) |plan| {
            const fd = switch (plan.source) {
                .new_resident => |value| value.readiness_fd,
                else => continue,
            };
            try stepped.ready_set.add(fd);
            readiness_fds[readiness_added] = fd;
            readiness_added += 1;
        },
    }
    try self.core.defineTransports(profiles, canonical);
    for (registrations, prepared, canonical, indices) |registration, plan, transport, *out_index| {
        const index = plan.residentIndex();
        switch (plan.source) {
            .new_resident => |value| {
                std.debug.assert(value.index == self.residents.items.len);
                self.residents.appendAssumeCapacity(.{
                    .resident = registration.resident,
                    .readiness_fd = value.readiness_fd,
                });
            },
            .resident => {},
        }
        self.providers.appendAssumeCapacity(.{
            .transport = transport,
            .designator_scheme = registration.profile.designator_scheme,
            .resident = index,
        });
        out_index.* = index;
    }
}
