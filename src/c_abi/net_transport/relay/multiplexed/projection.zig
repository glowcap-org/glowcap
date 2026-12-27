//! C projection of one relay multiplexed runtime.
//!
//! The runtime owns scheduling, connections, listeners, and retained failures.
//! The projection owns only caller-view validation and the fixed C callback
//! table. It translates each runtime outcome once and retains no policy or
//! mutable state.

const std = @import("std");

const foundation = @import("foundation");
const model = @import("model");
const c = @import("c_abi_shared");
const failure_projection = @import("../failure/projection.zig");

const multiplexed = c.multiplexed_transport;
const GLOWCAP_OK = c.GLOWCAP_OK;
const GLOWCAP_ERR_NULL_POINTER = c.GLOWCAP_ERR_NULL_POINTER;
const GLOWCAP_ERR_INVALID_ARGUMENT = c.GLOWCAP_ERR_INVALID_ARGUMENT;
const GLOWCAP_ERR_INTERNAL = c.GLOWCAP_ERR_INTERNAL;
const GLOWCAP_ERR_WOULD_BLOCK = c.GLOWCAP_ERR_WOULD_BLOCK;
const GLOWCAP_ERR_CLOSED = c.GLOWCAP_ERR_CLOSED;
const GLOWCAP_ERR_IO = c.GLOWCAP_ERR_IO;

const EV_CONNECT = multiplexed.GLOWCAP_MULTIPLEXED_EV_CONNECT;
const EV_LISTEN = multiplexed.GLOWCAP_MULTIPLEXED_EV_LISTEN;

pub fn Projection(
    comptime Runtime: type,
    comptime Listener: type,
    comptime Connection: type,
) type {
    return struct {
        pub fn transport(runtime: *Runtime) c.GlowcapMultiplexedTransport {
            return .{
                .abi_version = multiplexed.GLOWCAP_MULTIPLEXED_TRANSPORT_ABI_VERSION,
                .struct_size = @sizeOf(c.GlowcapMultiplexedTransport),
                .ctx = runtime,
                .readiness_fd = readinessFd,
                .drain_ready = drainReady,
                .start_connect = startConnect,
                .finish_connect = finishConnect,
                .cancel_connect = cancelConnect,
                .listen = listen,
                .finish_listen = finishListen,
                .cancel_listen = cancelListen,
                .listener_locator = listenerLocator,
                .listener_advertise = listenerAdvertise,
                .finish_accept = finishAccept,
                .stop_listen = stopListen,
                .try_read = tryRead,
                .try_write = tryWrite,
                .conn_close = connClose,
                .conn_take_failure = connTakeFailure,
                .conn_remote_key = connRemoteKey,
            };
        }

        fn runtimeFrom(ctx: ?*anyopaque) *Runtime {
            return @ptrCast(@alignCast(ctx.?));
        }

        fn listenerFrom(value: ?*anyopaque) *Listener {
            return @ptrCast(@alignCast(value.?));
        }

        fn readinessFd(ctx: ?*anyopaque) callconv(.c) i32 {
            return runtimeFrom(ctx).ready_wake.read;
        }

        fn drainReady(
            ctx: ?*anyopaque,
            out: ?[*]c.GlowcapMultiplexedReadyEvent,
            cap: usize,
            out_count: ?*usize,
            out_failure: ?*c.GlowcapProviderFailure,
        ) callconv(.c) i32 {
            const runtime = runtimeFrom(ctx);
            const count_slot = out_count orelse return c.transport_provider.failProvider(
                out_failure,
                GLOWCAP_ERR_NULL_POINTER,
                error.NullPointer,
            );
            const output = out orelse if (cap == 0) null else return c.transport_provider.failProvider(
                out_failure,
                GLOWCAP_ERR_NULL_POINTER,
                error.NullPointer,
            );
            runtime.ready_wake.drain() catch {
                runtime.noteFailure(error.WakeDrainFailed);
                // The reactor may still be polling borrowed listener pointers.
                // Only it can hand them back after the last poll.
                runtime.signalControl();
                return c.transport_provider.failProvider(out_failure, GLOWCAP_ERR_IO, error.WakeDrainFailed);
            };
            runtime.mutex.lock();
            defer runtime.mutex.unlock();
            var total: usize = 0;

            switch (runtime.listener) {
                .starting => |setup| if (setup.state != .running and setup.state != .cancelled and
                    !setup.announced and total < cap)
                {
                    setup.announced = true;
                    output.?[total] = .{ .subject = setup.route_id, .events = EV_LISTEN };
                    total += 1;
                },
                .active => |listener| if (total < cap) {
                    if (listener.pendingLocked()) |pending| {
                        const events = switch (pending) {
                            .accept => multiplexed.GLOWCAP_MULTIPLEXED_EV_ACCEPT,
                            .listen => EV_LISTEN,
                        };
                        listener.readiness.store(.announced, .release);
                        output.?[total] = .{ .subject = listener.route_id, .events = events };
                        total += 1;
                    }
                },
                .empty => {},
            }
            for (runtime.jobs.items) |job| {
                if (total == cap) break;
                if (!job.readyLocked()) continue;
                job.announced = true;
                output.?[total] = .{ .subject = job.request_id, .events = EV_CONNECT };
                total += 1;
            }
            for (runtime.connections.values()) |conn| {
                if (total == cap) break;
                const events = conn.takeEventsLocked();
                if (events == 0) continue;
                output.?[total] = .{ .subject = conn.id, .events = events };
                total += 1;
            }
            if (hasReadyLocked(runtime)) runtime.signalReady();
            count_slot.* = total;
            return GLOWCAP_OK;
        }

        fn hasReadyLocked(runtime: *Runtime) bool {
            switch (runtime.listener) {
                .starting => |setup| if (setup.state != .running and setup.state != .cancelled and !setup.announced)
                    return true,
                .active => |listener| if (listener.pendingLocked() != null) return true,
                .empty => {},
            }
            for (runtime.jobs.items) |job| {
                if (job.readyLocked()) return true;
            }
            for (runtime.connections.values()) |conn| {
                if (conn.hasEventsLocked()) return true;
            }
            return false;
        }

        fn startConnect(
            ctx: ?*anyopaque,
            request_id: u64,
            locator_view: ?*const c.GlowcapLocatorView,
            options: ?*const c.GlowcapTransportOperationOptions,
            _: ?*const c.GlowcapDialOrigin,
            out_failure: ?*c.GlowcapProviderFailure,
        ) callconv(.c) i32 {
            if (!c.transport_provider.operationOptionsAreInherited(options))
                return c.transport_provider.failProvider(out_failure, GLOWCAP_ERR_INVALID_ARGUMENT, error.InvalidOptions);
            const runtime = runtimeFrom(ctx);
            const view = locator_view orelse return c.transport_provider.failProvider(
                out_failure,
                GLOWCAP_ERR_NULL_POINTER,
                error.NullPointer,
            );
            var hint_stack: [c.locator_adapter.inline_hint_capacity]model.HintEntry = undefined;
            var borrowed = c.locator_adapter.BorrowedLocator.init(runtime.allocator, view, &hint_stack) catch |err| {
                const code = c.locatorAdapterErrorCode(err);
                return c.transport_provider.failProvider(out_failure, code, err);
            };
            defer borrowed.deinit(runtime.allocator);
            runtime.startDial(request_id, borrowed.value) catch |err| {
                const code = c.netlayerFailureCode(err);
                return c.transport_provider.failProvider(out_failure, code, err);
            };
            runtime.signalControl();
            return GLOWCAP_OK;
        }

        fn finishConnect(
            ctx: ?*anyopaque,
            request_id: u64,
            out_conn: ?*u64,
            out_failure: ?*c.GlowcapProviderFailure,
        ) callconv(.c) i32 {
            const runtime = runtimeFrom(ctx);
            const slot = out_conn orelse {
                const cleanup = runtime.cancelDial(request_id);
                var failure = foundation.FailureChain.init(error.NullPointer);
                if (cleanup) |later| failure.noteChain(later);
                return c.transport_provider.failProviderChain(
                    out_failure,
                    GLOWCAP_ERR_NULL_POINTER,
                    failure,
                    failure_projection.release,
                );
            };
            const id = switch (runtime.finishDial(request_id)) {
                .connected => |connected| connected,
                .failed => |failure| return failure_projection.failDial(out_failure, failure),
            };
            slot.* = id;
            return GLOWCAP_OK;
        }

        fn cancelConnect(ctx: ?*anyopaque, request_id: u64, out_failure: ?*c.GlowcapProviderFailure) callconv(.c) i32 {
            if (runtimeFrom(ctx).cancelDial(request_id)) |failure|
                return c.transport_provider.failProviderChain(
                    out_failure,
                    GLOWCAP_ERR_IO,
                    failure,
                    failure_projection.release,
                );
            return GLOWCAP_OK;
        }

        fn listen(
            ctx: ?*anyopaque,
            route_id: u64,
            transport_name: ?[*]const u8,
            transport_len: usize,
            requested_designator: ?[*]const u8,
            requested_designator_len: usize,
            identity_designator: ?[*]const u8,
            identity_designator_len: usize,
            options: ?*const c.GlowcapTransportOperationOptions,
            out_result: ?*c.GlowcapListenResult,
            out_failure: ?*c.GlowcapProviderFailure,
        ) callconv(.c) i32 {
            if (!c.transport_provider.operationOptionsAreInherited(options))
                return c.transport_provider.failProvider(out_failure, GLOWCAP_ERR_INVALID_ARGUMENT, error.InvalidOptions);
            const runtime = runtimeFrom(ctx);
            const result = out_result orelse
                return c.transport_provider.failProvider(out_failure, GLOWCAP_ERR_NULL_POINTER, error.NullPointer);
            const transport_bytes = c.sliceFromC(transport_name, transport_len) catch
                return c.transport_provider.failProvider(out_failure, GLOWCAP_ERR_NULL_POINTER, error.NullPointer);
            const requested = c.sliceFromC(requested_designator, requested_designator_len) catch
                return c.transport_provider.failProvider(out_failure, GLOWCAP_ERR_NULL_POINTER, error.NullPointer);
            const identity = c.sliceFromC(identity_designator, identity_designator_len) catch
                return c.transport_provider.failProvider(out_failure, GLOWCAP_ERR_NULL_POINTER, error.NullPointer);
            const listener = switch (runtime.listen(route_id, transport_bytes, requested, identity)) {
                .admitted => |admitted| admitted,
                .failed => |failure| {
                    const code = c.netlayerFailureCode(failure.cause);
                    return c.transport_provider.failProviderChain(
                        out_failure,
                        code,
                        failure,
                        c.netlayerFailureCode,
                    );
                },
            };
            result.* = switch (listener) {
                .ready => |value| .{
                    .state = c.GLOWCAP_LISTEN_READY,
                    .listener = value,
                    .attempt = null,
                    .readiness_fd = -1,
                },
                .pending => .{
                    .state = c.GLOWCAP_LISTEN_PENDING,
                    .listener = null,
                    .attempt = null,
                    .readiness_fd = -1,
                },
            };
            return GLOWCAP_OK;
        }

        fn finishListen(
            ctx: ?*anyopaque,
            route_id: u64,
            out_listener: ?*?*anyopaque,
            out_failure: ?*c.GlowcapProviderFailure,
        ) callconv(.c) i32 {
            const runtime = runtimeFrom(ctx);
            const slot = out_listener orelse {
                const cleanup = runtime.cancelListen(route_id);
                var failure = foundation.FailureChain.init(error.NullPointer);
                if (cleanup) |later| failure.noteChain(later);
                return c.transport_provider.failProviderChain(
                    out_failure,
                    GLOWCAP_ERR_NULL_POINTER,
                    failure,
                    failure_projection.release,
                );
            };
            const listener = switch (runtime.finishListen(route_id)) {
                .listener => |listener| listener,
                .failed => |failure| {
                    const code = c.netlayerFailureCode(failure.cause);
                    return c.transport_provider.failProviderChain(
                        out_failure,
                        code,
                        failure,
                        c.netlayerFailureCode,
                    );
                },
            };
            slot.* = listener;
            return GLOWCAP_OK;
        }

        fn cancelListen(ctx: ?*anyopaque, route_id: u64, out_failure: ?*c.GlowcapProviderFailure) callconv(.c) i32 {
            if (runtimeFrom(ctx).cancelListen(route_id)) |failure|
                return c.transport_provider.failProviderChain(
                    out_failure,
                    GLOWCAP_ERR_IO,
                    failure,
                    failure_projection.release,
                );
            return GLOWCAP_OK;
        }

        fn listenerLocator(
            ctx: ?*anyopaque,
            sink_ctx: ?*anyopaque,
            sink: c.GlowcapLocatorSinkFn,
            out_failure: ?*c.GlowcapProviderFailure,
        ) callconv(.c) i32 {
            const listener = listenerFrom(ctx);
            if (listener.stopped.load(.acquire))
                return c.transport_provider.failProvider(out_failure, GLOWCAP_ERR_CLOSED, error.Closed);
            return c.transport_provider.publishLocator(listener.runtime.allocator, listener.locator, sink_ctx, sink, out_failure);
        }

        fn listenerAdvertise(
            ctx: ?*anyopaque,
            locator_view: ?*const c.GlowcapLocatorView,
            sink_ctx: ?*anyopaque,
            sink: c.GlowcapLocatorSinkFn,
            out_failure: ?*c.GlowcapProviderFailure,
        ) callconv(.c) i32 {
            const listener = listenerFrom(ctx);
            if (listener.stopped.load(.acquire))
                return c.transport_provider.failProvider(out_failure, GLOWCAP_ERR_CLOSED, error.Closed);
            const view = locator_view orelse
                return c.transport_provider.failProvider(out_failure, GLOWCAP_ERR_NULL_POINTER, error.NullPointer);
            var hints: [c.locator_adapter.inline_hint_capacity]model.HintEntry = undefined;
            var borrowed = c.locator_adapter.BorrowedLocator.init(listener.runtime.allocator, view, &hints) catch |err|
                return c.transport_provider.failProvider(out_failure, c.locatorAdapterErrorCode(err), err);
            defer borrowed.deinit(listener.runtime.allocator);
            listener.io_mutex.lock();
            defer listener.io_mutex.unlock();
            if (listener.io_state != .live)
                return c.transport_provider.failProvider(out_failure, GLOWCAP_ERR_CLOSED, error.Closed);
            const canonical = listener.raw.canonicalizeLocator(listener.runtime.allocator, borrowed.value) catch |err|
                return c.transport_provider.failProvider(out_failure, GLOWCAP_ERR_INVALID_ARGUMENT, err);
            defer model.freePeerLocator(listener.runtime.allocator, canonical);
            return c.transport_provider.publishLocator(listener.runtime.allocator, canonical, sink_ctx, sink, out_failure);
        }

        fn finishAccept(
            listener_raw: ?*anyopaque,
            out_conn: ?*u64,
            out_failure: ?*c.GlowcapProviderFailure,
        ) callconv(.c) i32 {
            const listener = listenerFrom(listener_raw);
            const slot = out_conn orelse
                return c.transport_provider.failProvider(out_failure, GLOWCAP_ERR_NULL_POINTER, error.NullPointer);
            if (listener.stopped.load(.acquire))
                return c.transport_provider.failProvider(out_failure, GLOWCAP_ERR_CLOSED, error.Closed);
            listener.io_mutex.lock();
            defer listener.io_mutex.unlock();
            if (listener.io_state == .joining) return GLOWCAP_ERR_WOULD_BLOCK;
            if (listener.io_state != .live) {
                if (listener.io_state == .failed) {
                    if (listener.raw.takeFailure()) |failure| listener.noteFailure(failure);
                }
                const failure = listener.claimFailure() orelse foundation.FailureChain.init(error.ConnectionLost);
                return c.transport_provider.failProviderChain(out_failure, GLOWCAP_ERR_IO, failure, failure_projection.release);
            }
            // Taking the arrival restores the reactor's interest in the next.
            if (listener.readiness.swap(.armed, .acq_rel) != .armed) listener.runtime.signalControl();
            const acceptable = listener.raw.waitAcceptable(0) catch |err| {
                const failure = listener.raw.takeFailure() orelse foundation.FailureChain.init(err);
                return c.transport_provider.failProviderChain(out_failure, GLOWCAP_ERR_IO, failure, failure_projection.release);
            };
            if (!acceptable) return GLOWCAP_ERR_WOULD_BLOCK;
            var raw = listener.raw.accept(listener.runtime.allocator) catch |err| {
                const failure = listener.raw.takeFailure() orelse foundation.FailureChain.init(err);
                return c.transport_provider.failProviderChain(out_failure, GLOWCAP_ERR_IO, failure, failure_projection.release);
            };
            const conn = listener.runtime.allocator.create(Connection) catch |err| {
                var failure = foundation.FailureChain.init(err);
                if (raw.close()) |cleanup| failure.noteChain(cleanup);
                c.transport_provider.setProviderFailureChain(
                    out_failure,
                    GLOWCAP_ERR_INTERNAL,
                    failure,
                    failure_projection.release,
                );
                return c.GLOWCAP_ACCEPT_ARRIVAL_FAILED;
            };
            conn.* = Connection.init(raw);
            listener.runtime.mutex.lock();
            defer listener.runtime.mutex.unlock();
            const id = listener.runtime.addConnectionLocked(conn) catch |err| {
                var failure = foundation.FailureChain.init(err);
                if (conn.raw.close()) |cleanup| failure.noteChain(cleanup);
                listener.runtime.allocator.destroy(conn);
                const code: i32 = if (err == error.OutOfMemory) GLOWCAP_ERR_INTERNAL else GLOWCAP_ERR_CLOSED;
                c.transport_provider.setProviderFailureChain(
                    out_failure,
                    code,
                    failure,
                    failure_projection.release,
                );
                return c.GLOWCAP_ACCEPT_ARRIVAL_FAILED;
            };
            slot.* = id;
            if (conn.claimLocked(.accept)) listener.runtime.signalReady();
            listener.runtime.signalControl();
            return GLOWCAP_OK;
        }

        fn stopListen(listener_raw: ?*anyopaque, out_failure: ?*c.GlowcapProviderFailure) callconv(.c) i32 {
            const listener = listenerFrom(listener_raw);
            return switch (listener.runtime.stopListen(listener)) {
                .complete => GLOWCAP_OK,
                .pending => GLOWCAP_ERR_WOULD_BLOCK,
                .failed => |failure| c.transport_provider.failProviderChain(
                    out_failure,
                    GLOWCAP_ERR_IO,
                    failure.chain,
                    failure_projection.release,
                ),
            };
        }

        fn tryRead(ctx: ?*anyopaque, conn_id: u64, buf: ?[*]u8, cap: usize) callconv(.c) isize {
            const runtime = runtimeFrom(ctx);
            const dest = buf orelse return -1;
            const state = runtime.lockConnectionIo(conn_id, .transfer) orelse return -1;
            // A HUP publishes READABLE|CLOSED. Reads remain legal until
            // explicit release drains the final bytes and observes clean EOF.
            const outcome = state.tryReadLocked(dest[0..cap]);
            state.io_mutex.unlock();
            if (outcome.signal_control) runtime.signalControl();
            if (outcome.signal_ready) runtime.signalReady();
            return outcome.count;
        }

        fn tryWrite(ctx: ?*anyopaque, conn_id: u64, bytes: ?[*]const u8, len: usize) callconv(.c) isize {
            const runtime = runtimeFrom(ctx);
            const source = bytes orelse return -1;
            const state = runtime.lockConnectionIo(conn_id, .transfer) orelse return -1;
            const outcome = state.tryWriteLocked(source[0..len]);
            state.io_mutex.unlock();
            if (outcome.signal_control) runtime.signalControl();
            if (outcome.signal_ready) runtime.signalReady();
            return outcome.count;
        }

        fn connTakeFailure(
            ctx: ?*anyopaque,
            conn_id: u64,
            out_failure: ?*c.GlowcapProviderFailure,
        ) callconv(.c) void {
            const slot = out_failure orelse return;
            slot.* = std.mem.zeroes(c.GlowcapProviderFailure);
            const runtime = runtimeFrom(ctx);
            const state = runtime.lockConnectionIo(conn_id, .take_failure) orelse return;
            defer state.io_mutex.unlock();
            if (state.raw.takeFailure()) |failure| state.noteFailure(failure);
            const failure = state.claimFailure() orelse return;
            c.transport_provider.setProviderFailureChain(
                slot,
                GLOWCAP_ERR_IO,
                failure,
                failure_projection.release,
            );
        }

        fn connClose(
            ctx: ?*anyopaque,
            conn_id: u64,
            out_failure: ?*c.GlowcapProviderFailure,
        ) callconv(.c) i32 {
            const runtime = runtimeFrom(ctx);
            runtime.mutex.lock();
            const state = runtime.driverConnectionLocked(conn_id) orelse {
                runtime.mutex.unlock();
                return GLOWCAP_OK;
            };
            if (runtime.hasTerminalFailure()) {
                // This close may remove the connection before the reactor
                // can deliver its final event. The runtime lock orders both
                // paths, including a failure already claimed by the driver.
                if (!runtime.terminal_dispatched) state.noteFailure(runtime.recordedFailure().?);
                if (!state.release_complete) {
                    state.closeAndRetain();
                    state.release_complete = true;
                }
            }
            // An arrival refused before its first I/O has no application
            // bytes to flush and no wire to collect a later CLOSED. Discard
            // it like a cancelled registration, without waiting on the peer.
            if (state.claim == .arrival and !state.release_complete) {
                state.closeAndRetain();
                state.release_complete = true;
            }
            if (state.release_complete) {
                const failure = state.claimFailure();
                std.debug.assert(runtime.connections.swapRemove(conn_id));
                runtime.mutex.unlock();
                runtime.allocator.destroy(state);
                if (failure) |reported|
                    return c.transport_provider.failProviderChain(
                        out_failure,
                        GLOWCAP_ERR_IO,
                        reported,
                        failure_projection.release,
                    );
                return GLOWCAP_OK;
            }
            if (state.release_requested.load(.acquire)) {
                runtime.mutex.unlock();
                return GLOWCAP_ERR_WOULD_BLOCK;
            }
            // The reactor publishes this connection's events under its I/O
            // lock. Taking it here means no event from before the request
            // can land after the clear and reach the driver as the close.
            state.io_mutex.lock();
            state.release_requested.store(true, .release);
            _ = state.events.fetchAnd(0, .acq_rel);
            state.io_mutex.unlock();
            runtime.mutex.unlock();
            runtime.signalControl();
            return GLOWCAP_ERR_WOULD_BLOCK;
        }

        fn connRemoteKey(_: ?*anyopaque, _: u64, _: ?[*]u8) callconv(.c) i32 {
            // A relay authenticates neither endpoint. Noise, when selected,
            // is a Host channel; its verified key does not belong to this ABI.
            return 0;
        }
    };
}
