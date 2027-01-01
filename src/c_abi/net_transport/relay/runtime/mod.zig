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
        self.profile_abi[@backingInt(Profile.clear_keyed)] =
            c.transport_provider.profileFromMetadata(profileMetadata(.clear_keyed));
        self.profile_abi[@backingInt(Profile.noise)] =
            c.transport_provider.profileFromMetadata(profileMetadata(.noise));
        self.multiplexed_transport = MultiplexedProjection.transport(&self.runtime);
        self.entries[@backingInt(Profile.clear_keyed)] = .{
            .profile = &self.profile_abi[@backingInt(Profile.clear_keyed)],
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
const ListenerSetup = listener_state.Setup(ListenerState);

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
    EV_CLOSED,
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
    /// Under mutex, the reactor has handed its terminal cause to every connection.
    terminal_dispatched: bool = false,
    mutex: net.sync.SpinLock = .{},
    listener: ListenerSlot = .empty,
    connection_ids: foundation.id_issuer.IdIssuer = .{},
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
        // Seal admission under the same lock a dial takes to publish its
        // connection. The reactor already drives all close deadlines. Its
        // thread join is the barrier for this final batch too.
        self.mutex.lock();
        self.stopping.store(true, .release);
        for (self.connections.values()) |conn| conn.release_requested.store(true, .release);
        self.mutex.unlock();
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
                if (Reactor.destroyListenerSetup(self, setup)) |failure| self.noteCleanupFailure(failure);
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
        // The worker retired these dials before shutdown. Their driver
        // never claimed the cleanup, so release is its last recipient.
        for (self.jobs.items) |job| {
            if (job.cleanup) |cleanup| self.noteCleanupFailure(cleanup);
            Reactor.destroyDial(self, job);
        }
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

    /// True once release began or the reactor's terminal failure ended it.
    /// Either way nothing would poll a new dial, listener, or connection.
    pub fn refusesWork(self: *const MultiplexedRuntime) bool {
        return self.stopping.load(.acquire) or self.hasTerminalFailure();
    }

    pub fn signalReady(self: *MultiplexedRuntime) void {
        _ = self.ready_wake.nudge() catch {
            self.noteFailure(error.WakeNudgeFailed);
        };
    }

    pub fn addConnectionLocked(self: *MultiplexedRuntime, conn: *ConnState) !u64 {
        if (self.refusesWork()) return error.Closing;
        const id = self.connection_ids.peek() orelse return error.Closing;
        try self.connections.putNoClobber(self.allocator, id, conn);
        conn.id = id;
        self.connection_ids.commit(id);
        return id;
    }

    /// Only the reactor can name a connection before finish_connect or
    /// finish_accept gives its id to the driver.
    pub fn driverConnectionLocked(self: *MultiplexedRuntime, id: u64) ?*ConnState {
        const conn = self.connections.get(id) orelse return null;
        return if (conn.claim != .unclaimed) conn else null;
    }

    /// Take the I/O lock while the table still owns the connection. Both
    /// cancellation and release join that lock under the runtime lock.
    /// After release completes only conn_close may collect the result.
    /// Only a driver read or write turns an untouched arrival active.
    pub fn lockConnectionIo(
        self: *MultiplexedRuntime,
        id: u64,
        comptime purpose: enum { transfer, take_failure, reactor },
    ) ?*ConnState {
        self.mutex.lock();
        defer self.mutex.unlock();
        const conn = switch (purpose) {
            .transfer, .take_failure => self.driverConnectionLocked(id),
            .reactor => self.connections.get(id),
        } orelse return null;
        if (conn.release_complete) return null;
        if (purpose == .reactor and (conn.release_requested.load(.acquire) or conn.closed.load(.acquire))) return null;
        if (purpose == .transfer and conn.claim == .arrival) conn.claim = .active;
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
            .raw = raw,
            .route_id = route_id,
        };

        self.mutex.lock();
        if (self.refusesWork() or self.listener != .empty) {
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
        if (setup.state == .running or setup.state == .cancelled) {
            setup.state = .cancelled;
            self.mutex.unlock();
            self.signalControl();
            return .{ .failed = .init(error.BindFailed) };
        }
        if (setup.state != .succeeded) {
            self.listener = .empty;
            self.mutex.unlock();
            return .{ .failed = Reactor.destroyListenerSetup(self, setup) orelse .init(error.BindFailed) };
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
                    self.listener = .empty;
                    self.mutex.unlock();
                    return Reactor.destroyListenerSetup(self, setup);
                }
                setup.state = .cancelled;
            },
            .active => |listener| {
                if (listener.route_id != route_id or !listener.retired or !listener.stopped.load(.acquire)) {
                    self.mutex.unlock();
                    return null;
                }
                self.listener = .empty;
                self.mutex.unlock();
                return Reactor.destroyListener(self, listener);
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
                if (listener.retired) {
                    self.listener = .empty;
                    self.mutex.unlock();
                    const failure = Reactor.destroyListener(self, listener);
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
