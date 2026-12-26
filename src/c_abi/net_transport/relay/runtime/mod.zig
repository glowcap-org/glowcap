//! The relay archive's multiplexed runtime adapter. It adapts the blocking Mbed
//! TLS relay carrier to the generic C multiplexed-provider table and owns
//! readiness, cancellation, and teardown. It moves opaque WebSocket bytes only.
//! The archive facade owns exported C handles. CapTP framing and Noise_XK
//! remain Host policy.

const std = @import("std");

const foundation = @import("foundation");
const model = @import("model");
const net = @import("net");
const c = @import("c_abi_shared");
const relay_tls = @import("relay_tls");
const connection_state = @import("../connection/state.zig");
const contract = @import("../contract.zig");
const dial_lifecycle = @import("../dial/lifecycle.zig");
const dial_state = @import("../dial/state.zig");
const failure_projection = @import("../failure/projection.zig");
const failure_state = @import("../failure/state.zig");
const listener_state = @import("../listener/state.zig");
const multiplexed_projection = @import("../multiplexed/projection.zig");
const reactor_state = @import("../reactor/state.zig");
const reactor = @import("../reactor/mod.zig");
const runtime_lifecycle = @import("lifecycle.zig");

const GLOWCAP_OK = c.GLOWCAP_OK;

const multiplexed = c.multiplexed_transport;

const EV_CLOSED = multiplexed.GLOWCAP_MULTIPLEXED_EV_CLOSED;
const EV_ACCEPT = multiplexed.GLOWCAP_MULTIPLEXED_EV_ACCEPT;
const EV_LISTEN = multiplexed.GLOWCAP_MULTIPLEXED_EV_LISTEN;

const GlowcapRelayConfig = contract.GlowcapRelayConfig;
const Profile = contract.Profile;
const profile_count = contract.profile_count;
const profileMetadata = contract.metadata;
const profileForTransport = contract.forTransport;

pub const Payload = struct {
    threaded: std.Io.Threaded,
    allocator: std.mem.Allocator,
    references: std.atomic.Value(usize),
    relay: relay_tls.Provider,
    runtime: MultiplexedRuntime,
    profile_abi: [profile_count]c.GlowcapTransportProfile,
    entries: [profile_count]c.GlowcapTransportProviderEntry,
    multiplexed_transport: c.GlowcapMultiplexedTransport,
    provider: c.GlowcapTransportProvider,

    pub fn io(self: *Payload) std.Io {
        return self.threaded.io();
    }

    pub fn initProvider(self: *Payload) void {
        self.profile_abi[@backingInt(Profile.keyed)] =
            c.transport_provider.profileFromMetadata(profileMetadata(.keyed));
        self.profile_abi[@backingInt(Profile.noise)] =
            c.transport_provider.profileFromMetadata(profileMetadata(.noise));
        self.multiplexed_transport = MultiplexedProjection.transport(&self.runtime);
        self.entries[@backingInt(Profile.keyed)] = .{
            .profile = &self.profile_abi[@backingInt(Profile.keyed)],
            .execution_model = c.transport_provider.GLOWCAP_TRANSPORT_EXEC_MULTIPLEXED,
            .implementation = &self.multiplexed_transport,
        };
        self.entries[@backingInt(Profile.noise)] = .{
            .profile = &self.profile_abi[@backingInt(Profile.noise)],
            .execution_model = c.transport_provider.GLOWCAP_TRANSPORT_EXEC_MULTIPLEXED,
            .implementation = &self.multiplexed_transport,
        };
        self.provider = .{
            .abi_version = c.transport_provider.GLOWCAP_TRANSPORT_PROVIDER_ABI_VERSION,
            .struct_size = @sizeOf(c.GlowcapTransportProvider),
            .entries = &self.entries,
            .entry_count = self.entries.len,
            .lease_ctx = self,
            .same_configuration = providerSameConfiguration,
            .retain = c.transport_provider.retainCallback(Payload),
            .release = providerRelease,
        };
    }

    pub fn retain(self: *Payload) bool {
        return c.transport_provider.retainLive(&self.references);
    }

    pub fn release(self: *Payload) ?foundation.FailureChain {
        return runtime_lifecycle.release(self);
    }

    pub fn transportProvider(self: *const Payload) c.GlowcapTransportProvider {
        return self.provider;
    }
};

const ConnState = connection_state.State;

const ListenerState = listener_state.State(MultiplexedRuntime);
const ListenerSetup = listener_state.Setup(MultiplexedRuntime, ListenerState);

const DialState = dial_state.State(MultiplexedRuntime, Profile, ConnState);

const PollSubject = reactor_state.PollSubject(ListenerSetup, ListenerState);

/// The relay rendezvous route is keyed by durable designator, not channel
/// profile, so one runtime owns one logical listener route at a time.
const ListenerSlot = reactor_state.ListenerSlot(ListenerSetup, ListenerState);

const Reactor = reactor.Machine(
    MultiplexedRuntime,
    DialState,
    ListenerSetup,
    ListenerState,
    EV_ACCEPT,
    EV_CLOSED,
    EV_LISTEN,
);

const DialLifecycle = dial_lifecycle.Machine(
    MultiplexedRuntime,
    DialState,
    Reactor,
    profileForTransport,
);

const MultiplexedRuntime = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    payload: *Payload,
    control_wake: net.wake_channel.WakeChannel,
    ready_wake: net.wake_channel.WakeChannel,
    tasks: net.OperationOwner,
    thread: ?std.Thread = null,
    stopping: std.atomic.Value(bool) = .init(false),
    failures: failure_state.State = .{},
    mutex: net.sync.SpinLock = .{},
    listener: ListenerSlot = .empty,
    next_connection: u64 = 1,
    jobs: std.ArrayList(*DialState) = .empty,
    connections: std.array_hash_map.Auto(u64, *ConnState) = .empty,
    pollfds: std.ArrayList(std.posix.pollfd) = .empty,
    subjects: std.ArrayList(PollSubject) = .empty,

    pub fn init(self: *MultiplexedRuntime, payload: *Payload) !void {
        const control_wake = net.wake_channel.WakeChannel.open() catch
            return error.ConcurrencyUnavailable;
        errdefer control_wake.deinit();
        const ready_wake = net.wake_channel.WakeChannel.open() catch
            return error.ConcurrencyUnavailable;
        errdefer ready_wake.deinit();
        self.* = .{
            .allocator = payload.allocator,
            .io = payload.io(),
            .payload = payload,
            .control_wake = control_wake,
            .ready_wake = ready_wake,
            .tasks = undefined,
        };
        self.tasks.init(self.io) catch return error.ConcurrencyUnavailable;
        errdefer self.tasks.join();
        self.thread = std.Thread.spawn(.{}, Reactor.main, .{self}) catch
            return error.ConcurrencyUnavailable;
    }

    pub fn deinit(self: *MultiplexedRuntime) ?foundation.FailureChain {
        self.retireConnections();
        self.stopping.store(true, .release);
        self.signalControl();
        if (self.thread) |thread| {
            thread.join();
            self.thread = null;
        }

        self.tasks.shutdown();
        // The driver names a dial only by request id, so this runtime holds
        // every dial still in `jobs`: release each, and the worker retires it
        // once its task joins.
        self.mutex.lock();
        for (self.jobs.items) |job| _ = self.tasks.cancel(&job.operation);
        self.mutex.unlock();
        self.tasks.join();

        self.mutex.lock();
        switch (self.listener) {
            .empty => {},
            .starting => |setup| {
                var failure = setup.failure;
                if (Reactor.destroyListenerSetup(self, setup)) |cleanup| {
                    if (failure) |*first| first.noteChain(cleanup) else failure = cleanup;
                }
                if (failure) |reported| self.noteCleanupFailure(reported);
            },
            .active => |listener| if (Reactor.destroyListener(self, listener)) |failure|
                self.noteCleanupFailure(failure),
        }
        self.listener = .empty;
        for (self.connections.values()) |conn| {
            conn.closeAndRetain();
            if (conn.claimFailure()) |failure| self.noteCleanupFailure(failure);
            self.allocator.destroy(conn);
        }
        for (self.jobs.items) |job| Reactor.destroyDial(self, job);
        self.jobs.clearRetainingCapacity();
        self.mutex.unlock();

        self.jobs.deinit(self.allocator);
        self.connections.deinit(self.allocator);
        self.pollfds.deinit(self.allocator);
        self.subjects.deinit(self.allocator);
        self.ready_wake.deinit();
        self.control_wake.deinit();
        return self.failures.releaseOutcome();
    }

    /// Transfer every admitted connection to the reactor and wait for their
    /// close transactions together. Each connection owns its own deadline, so
    /// one stalled peer cannot serialize or strand the others. A terminal
    /// reactor failure already owns every connection's exact consequence and
    /// ends this wait. The abortive cleanup below is the final fallback.
    fn retireConnections(self: *MultiplexedRuntime) void {
        self.mutex.lock();
        for (self.connections.values()) |conn| {
            if (!conn.release_requested.swap(true, .acq_rel))
                _ = conn.events.fetchAnd(0, .acq_rel);
        }
        self.mutex.unlock();
        self.signalControl();

        while (!self.hasTerminalFailure()) {
            self.mutex.lock();
            var joined = true;
            for (self.connections.values()) |conn| {
                if (!conn.release_complete) {
                    joined = false;
                    break;
                }
            }
            self.mutex.unlock();
            if (joined) return;
            std.Io.sleep(self.io, .fromMilliseconds(1), .real) catch |err| {
                self.noteFailure(err);
                return;
            };
        }
    }

    pub fn resident(self: *MultiplexedRuntime, profile: Profile) *net.relay.Resident {
        return self.payload.relay.resident(profile);
    }

    pub fn signalControl(self: *MultiplexedRuntime) void {
        _ = self.control_wake.nudge() catch {
            self.noteFailure(error.WakeNudgeFailed);
        };
    }

    pub fn noteFailure(self: *MultiplexedRuntime, cause: anyerror) void {
        self.failures.noteTerminal(.init(cause));
    }

    pub fn noteCleanupFailure(self: *MultiplexedRuntime, later: foundation.FailureChain) void {
        self.failures.noteCleanup(later);
    }

    pub fn recordedFailure(self: *MultiplexedRuntime) ?foundation.FailureChain {
        return self.failures.terminalFailure();
    }

    pub fn hasTerminalFailure(self: *const MultiplexedRuntime) bool {
        return self.failures.hasTerminal();
    }

    pub fn signalReady(self: *MultiplexedRuntime) void {
        _ = self.ready_wake.nudge() catch {
            self.noteFailure(error.WakeNudgeFailed);
        };
    }

    pub fn addConnectionLocked(self: *MultiplexedRuntime, conn: *ConnState) !u64 {
        if (self.stopping.load(.acquire)) return error.Closing;
        if (self.next_connection == std.math.maxInt(u64)) return error.Closing;
        const id = self.next_connection;
        self.next_connection += 1;
        conn.id = id;
        try self.connections.putNoClobber(self.allocator, id, conn);
        return id;
    }

    /// Only the reactor can name a connection before finish_connect or
    /// finish_accept gives its id to the driver.
    pub fn driverConnectionLocked(self: *MultiplexedRuntime, id: u64) ?*ConnState {
        const conn = self.connections.get(id) orelse return null;
        return if (conn.claimed) conn else null;
    }

    /// Take the I/O lock while the table still owns the connection. Both
    /// cancellation and release join that lock under the runtime lock.
    /// After release completes only conn_close may collect the result.
    pub fn lockConnectionIo(self: *MultiplexedRuntime, id: u64, comptime caller: enum { driver, reactor }) ?*ConnState {
        self.mutex.lock();
        defer self.mutex.unlock();
        const conn = switch (caller) {
            .driver => self.driverConnectionLocked(id),
            .reactor => self.connections.get(id),
        } orelse return null;
        if (conn.release_complete) return null;
        if (caller == .reactor and (conn.release_requested.load(.acquire) or conn.closed.load(.acquire))) return null;
        conn.io_mutex.lock();
        return conn;
    }

    pub fn completeDial(self: *MultiplexedRuntime, job: *DialState, failure: net.netlayer.DialFailure) void {
        DialLifecycle.complete(self, job, failure);
    }

    pub fn startDial(self: *MultiplexedRuntime, request_id: u64, locator: model.PeerLocator) !void {
        return DialLifecycle.start(self, request_id, locator);
    }

    pub fn retireDialJob(self: *MultiplexedRuntime, job: *DialState) void {
        DialLifecycle.retire(self, job);
    }

    pub fn finishDial(self: *MultiplexedRuntime, request_id: u64) net.MultiplexedDialRawFinishOutcome {
        return DialLifecycle.finish(self, request_id);
    }

    pub fn cancelDial(self: *MultiplexedRuntime, request_id: u64) ?foundation.FailureChain {
        return DialLifecycle.cancel(self, request_id);
    }

    pub fn listen(
        self: *MultiplexedRuntime,
        route_id: u64,
        transport: []const u8,
        requested_designator: []const u8,
        identity_designator: []const u8,
    ) net.multiplexed_resident.MultiplexedResident.RawListenStartOutcome {
        const profile = profileForTransport(transport) orelse
            return .{ .failed = .init(error.InvalidAddress) };
        // The relay registers the Host's key. A requested designator must be
        // the Host's name under the profile.
        const identity = profile.known().metadata().durableName(identity_designator) orelse
            return .{ .failed = .init(error.InvalidAddress) };
        if (requested_designator.len != 0 and !std.mem.eql(u8, requested_designator, identity_designator))
            return .{ .failed = .init(error.InvalidAddress) };
        const raw = self.resident(profile).listenRaw(self.allocator, .{
            .designator = identity_designator,
            .identity = identity,
        }) catch |err| return .{ .failed = .init(err) };
        const setup = self.allocator.create(ListenerSetup) catch {
            var failure = net.netlayer.ListenFailure.init(error.OutOfMemory);
            if (raw.close()) |cleanup| failure.noteChain(cleanup);
            return .{ .failed = failure };
        };
        setup.* = .{
            .runtime = self,
            .raw = raw,
            .route_id = route_id,
        };

        self.mutex.lock();
        if (self.stopping.load(.acquire) or self.listener != .empty) {
            self.mutex.unlock();
            var failure = net.netlayer.ListenFailure.init(error.BindFailed);
            if (Reactor.destroyListenerSetup(self, setup)) |cleanup| failure.noteChain(cleanup);
            return .{ .failed = failure };
        }
        self.listener = .{ .starting = setup };
        self.mutex.unlock();
        self.signalControl();
        return .{ .admitted = .pending };
    }

    pub fn finishListen(
        self: *MultiplexedRuntime,
        route_id: u64,
    ) net.multiplexed_resident.MultiplexedResident.RawListenFinishOutcome {
        self.mutex.lock();
        const setup = switch (self.listener) {
            .starting => |value| value,
            .empty, .active => {
                self.mutex.unlock();
                return .{ .failed = .init(error.BindFailed) };
            },
        };
        if (setup.route_id != route_id) {
            self.mutex.unlock();
            return .{ .failed = .init(error.BindFailed) };
        }
        if (setup.state == .running) {
            setup.state = .cancelled;
            self.mutex.unlock();
            self.signalControl();
            return .{ .failed = .init(error.BindFailed) };
        }
        if (setup.state != .succeeded) {
            var failure = setup.failure orelse net.netlayer.ListenFailure.init(error.BindFailed);
            self.listener = .empty;
            self.mutex.unlock();
            if (Reactor.destroyListenerSetup(self, setup)) |cleanup| failure.noteChain(cleanup);
            return .{ .failed = failure };
        }
        const listener = setup.listener orelse {
            self.listener = .empty;
            self.mutex.unlock();
            var failure = net.netlayer.ListenFailure.init(error.BindFailed);
            if (Reactor.destroyListenerSetup(self, setup)) |cleanup| failure.noteChain(cleanup);
            return .{ .failed = failure };
        };
        setup.listener = null;
        self.listener = .{ .active = listener };
        self.mutex.unlock();
        self.allocator.destroy(setup);
        self.signalControl();
        return .{ .listener = listener };
    }

    pub fn cancelListen(self: *MultiplexedRuntime, route_id: u64) ?foundation.FailureChain {
        self.mutex.lock();
        switch (self.listener) {
            .starting => |setup| {
                if (setup.route_id != route_id) {
                    self.mutex.unlock();
                    return null;
                }
                if (setup.state == .retired) {
                    const failure = setup.failure;
                    self.listener = .empty;
                    self.mutex.unlock();
                    self.allocator.destroy(setup);
                    return failure;
                }
                setup.state = .cancelled;
            },
            .active => |listener| {
                if (listener.route_id != route_id or !listener.retired.load(.acquire)) {
                    self.mutex.unlock();
                    return null;
                }
                const failure = listener.claimFailure();
                self.listener = .empty;
                self.mutex.unlock();
                model.freePeerLocator(self.allocator, listener.locator);
                self.allocator.destroy(listener);
                return failure;
            },
            .empty => {},
        }
        self.mutex.unlock();
        self.signalControl();
        return null;
    }

    pub fn stopListen(self: *MultiplexedRuntime, listener: *ListenerState) net.multiplexed_resident.TeardownOutcome {
        self.mutex.lock();
        switch (self.listener) {
            .active => |active| if (active == listener) {
                if (listener.retired.load(.acquire)) {
                    const failure = listener.claimFailure();
                    self.listener = .empty;
                    self.mutex.unlock();
                    model.freePeerLocator(self.allocator, listener.locator);
                    self.allocator.destroy(listener);
                    return if (failure) |reported| .{ .failed = .{ .chain = reported } } else .complete;
                }
                _ = listener.stopped.swap(true, .acq_rel);
                self.mutex.unlock();
                self.signalControl();
                return .pending;
            },
            .empty, .starting => {},
        }
        self.mutex.unlock();
        self.signalControl();
        return .complete;
    }
};

const MultiplexedProjection = multiplexed_projection.Projection(
    MultiplexedRuntime,
    ListenerState,
    ConnState,
    Reactor.failRuntime,
);

fn providerSameConfiguration(ctx: ?*anyopaque, other_ctx: ?*anyopaque) callconv(.c) u8 {
    const left: *Payload = @ptrCast(@alignCast(ctx orelse return 0));
    const right: *Payload = @ptrCast(@alignCast(other_ctx orelse return 0));
    return @intFromBool(left.relay.sameConfiguration(&right.relay));
}

fn providerRelease(ctx: ?*anyopaque, out_failure: ?*c.GlowcapProviderFailure) callconv(.c) i32 {
    const payload: *Payload = @ptrCast(@alignCast(ctx orelse return GLOWCAP_OK));
    if (payload.release()) |failure| {
        c.setLastErrorChain("relay provider release", failure);
        const code = failure_projection.release(failure.cause);
        return c.transport_provider.failProviderChain(out_failure, code, failure, failure_projection.release);
    }
    return GLOWCAP_OK;
}
pub fn create(
    allocator: std.mem.Allocator,
    config: ?*const GlowcapRelayConfig,
    slot: *?*Payload,
) i32 {
    return runtime_lifecycle.create(Payload, allocator, config, slot);
}
