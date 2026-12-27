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

        fn closeListener(listener: *ListenerState, terminal: ?foundation.FailureChain) void {
            listener.io_mutex.lock();
            if (listener.io_state == .closed) {
                listener.io_mutex.unlock();
                return;
            }
            listener.io_state = .joining;
            listener.io_mutex.unlock();

            if (terminal) |failure| listener.noteFailure(failure);
            if (listener.raw.takeFailure()) |failure| listener.noteFailure(failure);
            if (listener.raw.close()) |cleanup| listener.noteFailure(cleanup);

            listener.io_mutex.lock();
            listener.io_state = .closed;
            listener.io_mutex.unlock();
        }

        pub fn destroyListener(
            runtime: *Runtime,
            listener: *ListenerState,
        ) ?net.netlayer.ListenerCloseFailure {
            closeListener(listener, null);
            const failure = listener.claimFailure();
            model.freePeerLocator(runtime.allocator, listener.locator);
            runtime.allocator.destroy(listener);
            return failure;
        }

        fn closeSetup(runtime: *Runtime, setup: *ListenerSetup) void {
            const cleanup = if (setup.listener) |listener|
                destroyListener(runtime, listener)
            else if (setup.raw) |raw|
                raw.close()
            else
                null;
            if (cleanup) |failure| foundation.latchFailure(&setup.failure, failure);
            setup.raw = null;
            setup.listener = null;
        }

        pub fn destroyListenerSetup(runtime: *Runtime, setup: *ListenerSetup) ?net.netlayer.ListenerCloseFailure {
            defer runtime.allocator.destroy(setup);
            closeSetup(runtime, setup);
            return setup.failure;
        }

        pub fn main(runtime: *Runtime) void {
            while (true) {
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
                if (reapReleasedConnections(runtime)) return;
                reapStoppedListener(runtime, null);
                reapCancelledListenerSetup(runtime);
            }
        }

        fn rebuildPollSet(runtime: *Runtime) error{OutOfMemory}!void {
            runtime.mutex.lock();
            defer runtime.mutex.unlock();
            runtime.pollfds.clearRetainingCapacity();
            runtime.subjects.clearRetainingCapacity();
            // The driver can rearm accept interest without this mutex.
            // Reserve the control and listener slots, then sample interest once.
            const wanted = 2 + runtime.connections.count();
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
            for (runtime.connections.values()) |conn| {
                if (conn.release_complete) continue;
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
                setup.state = .cancelled;
                setup.failure = failure;
            }
            runtime.mutex.unlock();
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
            if (listener.io_state != .live) return;
            const acceptable = listener.raw.waitAcceptable(0) catch |err| {
                // Readiness is the only recipient for this active-listener
                // failure. Treating it as not-ready would strand the listener.
                listener.noteFailure(listener.raw.takeFailure() orelse .init(err));
                listener.io_state = .failed;
                listener.accept_armed.store(false, .release);
                _ = listener.events.fetchOr(ev_accept, .acq_rel);
                runtime.signalReady();
                return;
            };
            if (bad) {
                listener.noteFailure(listener.raw.takeFailure() orelse .init(error.ConnectionLost));
                listener.io_state = .failed;
            }
            if (!bad and !acceptable) return;
            listener.accept_armed.store(false, .release);
            _ = listener.events.fetchOr(ev_accept, .acq_rel);
            runtime.signalReady();
        }

        fn connectionReady(runtime: *Runtime, id: u64, revents: c_short) void {
            const conn = runtime.lockConnectionIo(id, .reactor) orelse return;
            const ready = conn.reactLocked(revents);
            conn.io_mutex.unlock();
            if (ready) runtime.signalReady();
        }

        /// The first conn_close only requests retirement. Keep the tombstone
        /// until its EV_CLOSED recipient claims the joined close outcome.
        /// Return true once shutdown has closed the last admitted connection.
        fn reapReleasedConnections(runtime: *Runtime) bool {
            runtime.mutex.lock();
            defer runtime.mutex.unlock();
            const stopping = runtime.stopping.load(.acquire);
            var pending = false;
            var published = false;
            for (runtime.connections.values()) |conn| {
                if (conn.release_complete or !conn.release_requested.load(.acquire)) continue;
                if (!conn.advanceRelease(runtime.io)) {
                    pending = true;
                    continue;
                }
                conn.release_complete = true;
                if (stopping) continue;
                _ = conn.events.fetchOr(ev_closed, .acq_rel);
                published = true;
            }
            if (published) runtime.signalReady();
            return stopping and !pending;
        }

        /// The close joins the listener's registration, which can be inside
        /// a name lookup or a TLS handshake, so it runs off the runtime lock
        /// the driver's calls spin on. Only this thread retires a stopped
        /// listener, and `stop_listen` frees it only once it is retired.
        fn reapStoppedListener(runtime: *Runtime, terminal: ?foundation.FailureChain) void {
            runtime.mutex.lock();
            const stopped: ?*ListenerState = switch (runtime.listener) {
                .active => |listener| if ((terminal != null or listener.stopped.load(.acquire)) and
                    !listener.retired) listener else null,
                .empty, .starting => null,
            };
            runtime.mutex.unlock();
            const listener = stopped orelse return;
            closeListener(listener, terminal);
            runtime.mutex.lock();
            defer runtime.mutex.unlock();
            listener.retired = true;
            const event = if (listener.stopped.load(.acquire)) ev_listen else ev_accept;
            _ = listener.events.fetchOr(event, .acq_rel);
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
                closeSetup(runtime, value);
                runtime.mutex.lock();
                value.state = .retired;
                value.announced = false;
                runtime.mutex.unlock();
                runtime.signalReady();
            }
        }

        fn failRuntime(runtime: *Runtime) void {
            const terminal = runtime.recordedFailure() orelse
                foundation.FailureChain.init(error.ConnectionLost);
            runtime.mutex.lock();
            switch (runtime.listener) {
                .starting => |setup| if (setup.state != .retired) {
                    foundation.latchFailure(&setup.failure, terminal);
                    setup.state = .cancelled;
                },
                .active, .empty => {},
            }
            for (runtime.jobs.items) |job| {
                if (job.state == .running) {
                    job.stop_requested.store(true, .release);
                    job.state = .failed;
                    job.failure = .fromChain(error.ConnectionLost, terminal);
                }
            }
            for (runtime.connections.values()) |conn| {
                conn.noteFailure(terminal);
                conn.closed.store(true, .release);
                _ = conn.events.fetchOr(ev_closed, .acq_rel);
            }
            runtime.terminal_dispatched = true;
            runtime.mutex.unlock();
            runtime.signalReady();

            // This is the last reactor turn. Join registration here before
            // publishing its terminal event, even if stop has yet to arrive.
            reapCancelledListenerSetup(runtime);
            reapStoppedListener(runtime, terminal);
        }
    };
}
