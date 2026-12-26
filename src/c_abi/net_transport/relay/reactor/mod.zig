//! Poll reactor and terminal cleanup for the relay provider runtime.
//!
//! The runtime owns its tables and wake channels. The reactor owns the one
//! reactor thread's polling, readiness projection, and removal transactions.

const std = @import("std");

const foundation = @import("foundation");
const model = @import("model");
const net = @import("net");

pub fn Machine(
    comptime Runtime: type,
    comptime DialState: type,
    comptime ListenerSetup: type,
    comptime ListenerState: type,
    comptime ev_accept: u32,
    comptime ev_closed: u32,
    comptime ev_listen: u32,
) type {
    return struct {
        pub fn destroyDial(runtime: *Runtime, job: *DialState) void {
            model.freePeerLocator(runtime.allocator, job.locator);
            runtime.allocator.destroy(job);
        }

        pub fn detachJobLocked(runtime: *Runtime, job: *DialState) void {
            for (runtime.jobs.items, 0..) |candidate, i| {
                if (candidate == job) {
                    const removed = runtime.jobs.swapRemove(i);
                    std.debug.assert(removed == job);
                    return;
                }
            }
        }

        fn closeListenerLocked(listener: *ListenerState) ?net.netlayer.ListenerCloseFailure {
            listener.io_mutex.lock();
            defer listener.io_mutex.unlock();
            if (listener.closed.swap(true, .acq_rel)) return listener.claimFailure();
            if (listener.raw.takeFailure()) |failure| listener.noteFailure(failure);
            var failure = listener.claimFailure();
            if (listener.raw.close()) |cleanup| {
                if (failure) |*primary| primary.noteChain(cleanup) else failure = cleanup;
            }
            return failure;
        }

        pub fn destroyListener(
            runtime: *Runtime,
            listener: *ListenerState,
        ) ?net.netlayer.ListenerCloseFailure {
            const failure = closeListenerLocked(listener);
            model.freePeerLocator(runtime.allocator, listener.locator);
            runtime.allocator.destroy(listener);
            return failure;
        }

        pub fn destroyListenerSetup(
            runtime: *Runtime,
            setup: *ListenerSetup,
        ) ?net.netlayer.ListenerCloseFailure {
            const failure = if (setup.listener) |listener|
                destroyListener(runtime, listener)
            else if (setup.raw) |raw|
                raw.close()
            else
                setup.failure;
            setup.raw = null;
            setup.listener = null;
            runtime.allocator.destroy(setup);
            return failure;
        }

        pub fn main(runtime: *Runtime) void {
            while (!runtime.stopping.load(.acquire)) {
                if (runtime.hasTerminalFailure()) {
                    failRuntime(runtime);
                    return;
                }
                rebuildPollSet(runtime) catch |err| {
                    runtime.noteFailure(err);
                    failRuntime(runtime);
                    return;
                };
                // The wake is the fast path. Bounded polling is the recovery
                // path that lets a latched wake fault terminalize and join.
                _ = net.poll.wait(runtime.pollfds.items, 100) catch |err| {
                    runtime.noteFailure(err);
                    failRuntime(runtime);
                    return;
                };
                if (runtime.stopping.load(.acquire)) return;
                for (runtime.pollfds.items, runtime.subjects.items) |pollfd, subject| {
                    const revents = pollfd.revents;
                    if (revents == 0) continue;
                    switch (subject) {
                        .wake => runtime.control_wake.drain() catch {
                            runtime.noteFailure(error.WakeDrainFailed);
                            failRuntime(runtime);
                            return;
                        },
                        .listener_setup => |setup| listenerSetup(runtime, setup, revents),
                        .listener => |listener| listenerReady(runtime, listener, revents),
                        .connection => |id| connectionReady(runtime, id, revents),
                    }
                }
                reapReleasedConnections(runtime);
                reapStoppedListener(runtime);
                reapCancelledListenerSetup(runtime);
            }
        }

        fn rebuildPollSet(runtime: *Runtime) error{OutOfMemory}!void {
            runtime.mutex.lock();
            defer runtime.mutex.unlock();
            runtime.pollfds.clearRetainingCapacity();
            runtime.subjects.clearRetainingCapacity();
            const listener_count: usize = switch (runtime.listener) {
                .active => |listener| @intFromBool(listener.polled()),
                .starting => |setup| @intFromBool(setup.state == .running),
                .empty => 0,
            };
            const wanted = @as(usize, 1) + listener_count + runtime.connections.items.len;
            try runtime.pollfds.ensureTotalCapacity(runtime.allocator, wanted);
            try runtime.subjects.ensureTotalCapacity(runtime.allocator, wanted);
            runtime.pollfds.appendAssumeCapacity(.{
                .fd = runtime.control_wake.read,
                .events = std.posix.POLL.IN,
                .revents = 0,
            });
            runtime.subjects.appendAssumeCapacity(.wake);
            switch (runtime.listener) {
                .starting => |setup| if (setup.state == .running) {
                    const fd = setup.raw.?.readinessFd();
                    if (fd >= 0) {
                        runtime.pollfds.appendAssumeCapacity(.{
                            .fd = fd,
                            .events = std.posix.POLL.IN,
                            .revents = 0,
                        });
                        runtime.subjects.appendAssumeCapacity(.{ .listener_setup = setup });
                    }
                },
                .active => |listener| if (listener.polled()) {
                    const fd = listener.raw.readinessFd();
                    if (fd >= 0) {
                        runtime.pollfds.appendAssumeCapacity(.{
                            .fd = fd,
                            .events = std.posix.POLL.IN,
                            .revents = 0,
                        });
                        runtime.subjects.appendAssumeCapacity(.{ .listener = listener });
                    }
                },
                .empty => {},
            }
            for (runtime.connections.items) |conn| {
                conn.io_mutex.lock();
                const interest = conn.pollInterestLocked();
                const fd = if (interest != null) conn.raw.readinessFd() else -1;
                conn.io_mutex.unlock();
                const events = interest orelse continue;
                if (fd < 0) continue;
                runtime.pollfds.appendAssumeCapacity(.{
                    .fd = fd,
                    .events = events,
                    .revents = 0,
                });
                runtime.subjects.appendAssumeCapacity(.{ .connection = conn.id });
            }
        }

        fn failListenerSetup(
            runtime: *Runtime,
            setup: *ListenerSetup,
            failure: net.netlayer.ListenFailure,
        ) void {
            runtime.mutex.lock();
            const current = switch (runtime.listener) {
                .starting => |value| value == setup and setup.state == .running,
                .empty, .active => false,
            };
            if (current) {
                setup.state = .failed;
                setup.failure = failure;
            }
            runtime.mutex.unlock();
            if (current) runtime.signalReady();
        }

        fn listenerSetup(runtime: *Runtime, setup: *ListenerSetup, revents: c_short) void {
            if (revents & (std.posix.POLL.ERR | std.posix.POLL.HUP | std.posix.POLL.NVAL) != 0) {
                failListenerSetup(
                    runtime,
                    setup,
                    setup.raw.?.takeFailure() orelse .init(error.ConnectionLost),
                );
                return;
            }
            const established = setup.raw.?.waitEstablished(0) catch |err| {
                failListenerSetup(runtime, setup, setup.raw.?.takeFailure() orelse .init(err));
                return;
            };
            if (!established) return;
            const locator = setup.raw.?.localLocator(runtime.allocator) catch |err| {
                failListenerSetup(runtime, setup, .init(err));
                return;
            };
            const listener = runtime.allocator.create(ListenerState) catch {
                model.freePeerLocator(runtime.allocator, locator);
                failListenerSetup(runtime, setup, .init(error.OutOfMemory));
                return;
            };

            runtime.mutex.lock();
            const current = switch (runtime.listener) {
                .starting => |value| value == setup and setup.state == .running,
                .empty, .active => false,
            };
            if (current) {
                listener.* = .{
                    .runtime = runtime,
                    .raw = setup.raw.?,
                    .locator = locator,
                    .route_id = setup.route_id,
                };
                setup.listener = listener;
                setup.raw = null;
                setup.state = .succeeded;
            }
            runtime.mutex.unlock();
            if (!current) {
                runtime.allocator.destroy(listener);
                model.freePeerLocator(runtime.allocator, locator);
                return;
            }
            runtime.signalReady();
        }

        fn listenerReady(runtime: *Runtime, listener: *ListenerState, revents: c_short) void {
            if (listener.stopped.load(.acquire)) return;
            const bad = revents & (std.posix.POLL.ERR | std.posix.POLL.HUP | std.posix.POLL.NVAL) != 0;
            listener.io_mutex.lock();
            defer listener.io_mutex.unlock();
            if (listener.closed.load(.acquire)) return;
            const acceptable = listener.raw.waitAcceptable(0) catch |err| {
                // Readiness is the only recipient for this active-listener
                // failure. Treating it as not-ready would strand the listener.
                listener.noteFailure(listener.raw.takeFailure() orelse .init(err));
                listener.failed.store(true, .release);
                listener.accept_armed.store(false, .release);
                _ = listener.events.fetchOr(ev_accept, .acq_rel);
                runtime.signalReady();
                return;
            };
            if (bad) {
                listener.noteFailure(listener.raw.takeFailure() orelse .init(error.ConnectionLost));
                listener.failed.store(true, .release);
            }
            if (!bad and !acceptable) return;
            listener.accept_armed.store(false, .release);
            _ = listener.events.fetchOr(ev_accept, .acq_rel);
            runtime.signalReady();
        }

        /// The connection may have left the table since the poll set was
        /// built. Taking its I/O lock before the runtime lock is dropped keeps
        /// it alive for this call: whoever frees a connection removes it under
        /// the runtime lock and then waits for its I/O lock.
        fn connectionReady(runtime: *Runtime, id: u64, revents: c_short) void {
            runtime.mutex.lock();
            const conn = runtime.findConnectionLocked(id) orelse {
                runtime.mutex.unlock();
                return;
            };
            if (conn.closed.load(.acquire) or conn.release_requested.load(.acquire)) {
                runtime.mutex.unlock();
                return;
            }
            conn.io_mutex.lock();
            runtime.mutex.unlock();
            defer conn.io_mutex.unlock();
            if (conn.reactLocked(revents)) runtime.signalReady();
        }

        /// The first conn_close only requests retirement. Keep the tombstone
        /// until its EV_CLOSED recipient claims the joined close outcome.
        fn reapReleasedConnections(runtime: *Runtime) void {
            runtime.mutex.lock();
            defer runtime.mutex.unlock();
            var published = false;
            for (runtime.connections.items) |conn| {
                if (!conn.release_requested.load(.acquire) or
                    conn.release_complete.load(.acquire)) continue;
                if (conn.advanceRelease(runtime.io)) {
                    conn.release_complete.store(true, .release);
                    _ = conn.events.fetchOr(ev_closed, .acq_rel);
                    published = true;
                }
            }
            if (published) runtime.signalReady();
        }

        /// The close joins the listener's registration, which can be inside
        /// a name lookup or a TLS handshake, so it runs off the runtime lock
        /// the driver's calls spin on. Only this thread retires a stopped
        /// listener, and `stop_listen` frees it only once it is retired.
        fn reapStoppedListener(runtime: *Runtime) void {
            runtime.mutex.lock();
            const stopped: ?*ListenerState = switch (runtime.listener) {
                .active => |listener| if (listener.stopped.load(.acquire) and
                    !listener.retired.load(.acquire)) listener else null,
                .empty, .starting => null,
            };
            runtime.mutex.unlock();
            const listener = stopped orelse return;
            const failure = closeListenerLocked(listener);
            runtime.mutex.lock();
            defer runtime.mutex.unlock();
            if (failure) |reported| listener.noteFailure(reported);
            listener.retired.store(true, .release);
            _ = listener.events.fetchOr(ev_listen, .acq_rel);
            runtime.signalReady();
        }

        fn reapCancelledListenerSetup(runtime: *Runtime) void {
            runtime.mutex.lock();
            const setup: ?*ListenerSetup = switch (runtime.listener) {
                .starting => |value| if (value.state == .cancelled) value else null,
                .empty, .active => null,
            };
            runtime.mutex.unlock();
            if (setup) |value| {
                var failure = value.failure;
                if (value.listener) |listener| {
                    if (destroyListener(runtime, listener)) |cleanup| {
                        if (failure) |*first| first.noteChain(cleanup) else failure = cleanup;
                    }
                    value.listener = null;
                } else if (value.raw) |raw| {
                    if (raw.close()) |cleanup| {
                        if (failure) |*first| first.noteChain(cleanup) else failure = cleanup;
                    }
                    value.raw = null;
                }
                runtime.mutex.lock();
                value.failure = failure;
                value.state = .retired;
                value.announced = false;
                runtime.mutex.unlock();
                runtime.signalReady();
            }
        }

        pub fn failRuntime(runtime: *Runtime) void {
            const terminal = runtime.recordedFailure() orelse
                foundation.FailureChain.init(error.ConnectionLost);
            runtime.mutex.lock();
            defer runtime.mutex.unlock();
            switch (runtime.listener) {
                .starting => |setup| if (setup.state == .running) {
                    setup.state = .failed;
                    setup.failure = terminal;
                },
                .active => |listener| {
                    listener.noteFailure(terminal);
                    listener.failed.store(true, .release);
                    _ = listener.events.fetchOr(ev_accept, .acq_rel);
                },
                .empty => {},
            }
            for (runtime.jobs.items) |job| {
                if (job.state == .running) {
                    job.stop_requested.store(true, .release);
                    job.state = .failed;
                    job.failure = .fromChain(error.ConnectionLost, terminal);
                }
            }
            for (runtime.connections.items) |conn| {
                conn.noteFailure(terminal);
                conn.closed.store(true, .release);
                _ = conn.events.fetchOr(ev_closed, .acq_rel);
            }
            runtime.signalReady();
        }
    };
}
