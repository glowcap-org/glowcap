//! Listeners for the completion-backed onion adapter.
//!
//! A plain listener is the inner backend's own and passes through untouched.
//! An onion listener binds an inner listener, then publishes that exact bound
//! endpoint as a Tor onion service over one control connection. The control
//! connection stays open for the listener's lifetime, which is Tor's
//! undetached-service lifetime rule, so closing the listener withdraws the
//! service. One backend publishes one service.
//!
//! The publish conversation is a pending setup (ADR-0018): `open` binds the
//! inner listener and starts the control dial, and the conversation advances
//! one stage per completion on the adapter's own poll turns. It never blocks
//! the loop. `pending` reports an unfinished setup, `submitReady` completes
//! the runtime's listen-ready seat when the service exists or the setup has
//! failed, and the deadline is enforced on every turn the adapter sees.
//!
//! The listener owns one control conversation. A failed or withdrawn setup
//! answers its waiter immediately. Its storage stays pinned until the inner
//! backend returns the last operation that can still refer to it.

const std = @import("std");
const clock = @import("../../../clock.zig");
const completion = @import("../../../completion/loop.zig");
const failure_projection = @import("../../../completion/failure_projection.zig");
const onion_control = @import("../control.zig");
const onion_session = @import("../session.zig");
const socks5 = @import("../socks5.zig");

pub fn Machine(comptime Backend: type, comptime Inner: type, comptime Types: type) type {
    return struct {
        pub const ServiceId = [socks5.service_id_len]u8;
        const Identity = Types.Identity;

        /// A published service: its id, and the key that restores it. Tor
        /// returns the key only for a service it minted. A restored service
        /// keeps the key it was given.
        pub const Published = struct {
            service_id: [socks5.service_id_len]u8,
            key: [onion_session.service_key_cap]u8,
            key_len: usize,
        };

        /// `onion` names the inner listener the service forwards to.
        pub const Target = union(enum) {
            platform: Inner.ListenTarget,
            onion: Inner.ListenTarget,
        };

        pub const Address = union(enum) {
            platform: Inner.ListenerAddress,
            onion: ServiceId,
        };

        /// One stage of the pending publish conversation.
        pub const Stage = enum { connecting, auth_send, auth_recv, publish_send, publish_recv };

        /// The pending setup's own state.
        pub const Setup = struct {
            stage: Stage = .connecting,
            deadline_ms: i64,
            /// The bound endpoint the service forwards to, read off the inner
            /// listener at `open`.
            forward_port: u16,
            /// The outbound control line (AUTHENTICATE or ADD_ONION) and its
            /// send progress. Tor may take one line across several sends.
            request: [onion_control.max_line_bytes]u8 = undefined,
            request_len: usize = 0,
            request_offset: usize = 0,
            /// A submission the pool or queue refused, re-armed on a later
            /// turn.
            submit_owed: bool = false,
            /// Only a line split across completions needs a copy.
            line: [onion_control.max_line_bytes]u8 = undefined,
            line_len: usize = 0,
            lines_seen: usize = 0,
            /// The reply harvest, in Tor's reply-line order.
            published: Published = .{ .service_id = undefined, .key = undefined, .key_len = 0 },
            have_id: bool = false,
        };

        /// The published listener. Its service is set only once the setup's
        /// conversation has published it, and `failed` names the terminal
        /// cause of a setup that never will.
        pub const State = struct {
            fd: ?Inner.Fd = null,
            service: Published = undefined,
            setup: ?Setup = null,
            failed: ?anyerror = null,
            ready_ud: ?u64 = null,
            control_fd: ?Inner.Fd = null,
            /// One control operation and, during withdrawal, up to two
            /// closes. The last return releases the row and answers close.
            inflight: u8 = 0,
            closing: ?struct { user_data: u64, failure: ?anyerror = null } = null,

            pub fn idle(row: *const State) bool {
                return row.fd == null and row.inflight == 0;
            }
        };

        fn config(backend: *Backend) Types.ConfigType {
            return backend.config.?;
        }

        fn controlFd(backend: *const Backend) Inner.Fd {
            return backend.listener.control_fd.?;
        }

        /// Bind the listener and start the publish conversation. Returns the
        /// inner descriptor at once. The service follows asynchronously.
        pub fn open(backend: *Backend, target: Target) !Inner.Fd {
            const inner_target = switch (target) {
                .platform => |platform_target| return backend.inner.openListener(platform_target),
                .onion => |onion_target| onion_target,
            };
            // Control operations use one set of tags. A late completion must
            // never advance the next listener's conversation.
            if (!backend.listener.idle()) return error.ListenerAlreadyOpen;
            const cfg = config(backend);
            const control_target = cfg.control orelse return error.OnionControlNotConfigured;
            if (cfg.service_key.len > onion_session.service_key_cap) return error.ControlProtocolViolation;
            const fd = try backend.inner.openListener(inner_target);
            errdefer backend.inner.closeFd(fd);
            const bound = Inner.listenerPort(try backend.inner.listenerAddress(fd)) orelse
                return error.ListenerNotForwardable;
            const deadline = clock.nowMonotonicMs() + cfg.setup_timeout_ms;
            const control = try backend.inner.startDial(Types.setup_connect_ud, control_target);
            backend.listener = .{
                .fd = fd,
                .setup = .{ .deadline_ms = deadline, .forward_port = bound },
                .control_fd = control,
                .inflight = 1,
            };
            const published = &backend.listener.setup.?.published;
            @memcpy(published.key[0..cfg.service_key.len], cfg.service_key);
            published.key_len = cfg.service_key.len;
            return fd;
        }

        /// Whether the served listener is still finishing its publish setup.
        pub fn pending(backend: *const Backend, fd: Inner.Fd) bool {
            if (!owns(backend, fd)) return false;
            return backend.listener.setup != null and backend.listener.failed == null;
        }

        /// Complete `user_data` once the service exists (result 0) or the
        /// setup has terminally failed. A settled failure answers with its
        /// stored cause, so a late seat still learns the truth.
        pub fn submitReady(backend: *Backend, user_data: u64, fd: Inner.Fd) !void {
            if (!owns(backend, fd)) return error.ListenerClosed;
            const row = &backend.listener;
            if (row.ready_ud != null) return error.AlreadyAccepting;
            try backend.ready.reserve(backend.allocator, 1);
            row.ready_ud = user_data;
            if (!pending(backend, fd)) deliver(backend);
        }

        pub fn owns(backend: *const Backend, fd: Inner.Fd) bool {
            return backend.listener.fd == fd;
        }

        pub fn address(backend: *Backend, fd: Inner.Fd) !Address {
            if (owns(backend, fd)) {
                if (backend.listener.failed) |cause| return cause;
                if (backend.listener.setup != null) return error.ControlSetupPending;
                return .{ .onion = backend.listener.service.service_id };
            }
            return .{ .platform = try backend.inner.listenerAddress(fd) };
        }

        /// The key that restores the published service on `fd`. Null while
        /// the setup runs or failed, and for a platform listener.
        pub fn serviceKey(backend: *const Backend, fd: Inner.Fd) ?[]const u8 {
            if (!owns(backend, fd)) return null;
            if (backend.listener.setup != null or backend.listener.failed != null) return null;
            return backend.listener.service.key[0..backend.listener.service.key_len];
        }

        pub fn port(value: Address) ?u16 {
            return switch (value) {
                .platform => |platform_address| Inner.listenerPort(platform_address),
                .onion => null,
            };
        }

        /// With setup in flight, join the listener and control closes before
        /// publishing the result. The caller can reopen as soon as it lands.
        pub fn submitClose(backend: *Backend, user_data: u64, fd: Inner.Fd) !void {
            std.debug.assert(owns(backend, fd));
            const row = &backend.listener;
            if (row.inflight == 0) {
                try backend.inner.submitClose(user_data, fd);
            } else {
                try backend.ready.reserve(backend.allocator, 1);
                errdefer backend.ready.release(1);
                try backend.inner.submitClose(Types.setup_close_ud, fd);
                row.closing = .{ .user_data = user_data };
                row.inflight += 1;
            }
            withdraw(backend);
        }

        pub fn close(backend: *Backend, fd: Inner.Fd) void {
            std.debug.assert(owns(backend, fd));
            withdraw(backend);
            backend.inner.closeFd(fd);
        }

        fn withdraw(backend: *Backend) void {
            const row = &backend.listener;
            row.fd = null;
            if (row.failed != null) return retireFailed(backend);
            if (row.setup != null) return fail(backend, error.ListenerClosed);
            backend.inner.closeFd(controlFd(backend));
            backend.listener.control_fd = null;
            clearRow(backend);
        }

        /// End the pending setup. Its line buffers held the control
        /// credential and the service key, so they are wiped with it.
        fn retireSetup(backend: *Backend) void {
            const setup = &backend.listener.setup.?;
            std.crypto.secureZero(u8, std.mem.asBytes(setup));
            backend.listener.setup = null;
        }

        /// A direct release can leave a refused control close with no
        /// further poll. End the descriptor before destroying the backend.
        pub fn abandon(backend: *Backend) void {
            const row = &backend.listener;
            if (row.control_fd) |fd| {
                std.debug.assert(row.failed != null);
                backend.inner.closeFd(fd);
            }
        }

        /// Reset the listener row, wiping the service key it held.
        pub fn clearRow(backend: *Backend) void {
            std.crypto.secureZero(u8, std.mem.asBytes(&backend.listener));
            backend.listener = .{};
        }

        /// Advance setup or retire one operation after withdrawal. A failed
        /// setup can still owe the caller a close and the backend a borrow.
        pub fn advance(backend: *Backend, comp: completion.Completion) void {
            const row = &backend.listener;
            row.inflight -= 1;
            const op = Identity.op(comp.user_data);
            if (row.failed != null) {
                if (op == .send and row.setup != null) retireSetup(backend);
                if (row.closing) |*closing| {
                    if (op == .close and comp.result < 0 and closing.failure == null)
                        closing.failure = failure_projection.primary(comp, error.CloseFailed);
                }
                drop(backend, comp);
                return retireFailed(backend);
            }
            const setup = &(row.setup orelse return drop(backend, comp));
            if (op == .close) return drop(backend, comp);
            if (clock.nowMonotonicMs() >= setup.deadline_ms) {
                // The deadline may pass during the inner wait that produced
                // this record, so a borrowed receive still returns here.
                drop(backend, comp);
                return fail(backend, error.ControlSetupTimedOut);
            }
            const stage = setup.stage;
            switch (stage) {
                .connecting => {
                    drop(backend, comp);
                    if (op != .connect) return;
                    if (comp.result < 0) return fail(backend, error.ControlConnectionLost);
                    const auth = onion_control.writeAuthenticate(&setup.request, config(backend).auth) catch
                        return fail(backend, error.ControlProtocolViolation);
                    setup.request_len = auth.len;
                    setup.request_offset = 0;
                    setup.stage = .auth_send;
                    armSend(backend, setup);
                },
                .auth_send, .publish_send => {
                    drop(backend, comp);
                    if (op != .send) return;
                    if (comp.result <= 0) return fail(backend, error.ControlConnectionLost);
                    const sent: usize = @intCast(comp.result);
                    if (sent > setup.request_len - setup.request_offset)
                        return fail(backend, error.ControlProtocolViolation);
                    setup.request_offset += sent;
                    if (setup.request_offset != setup.request_len) return armSend(backend, setup);
                    setup.stage = if (stage == .auth_send) .auth_recv else .publish_recv;
                    setup.lines_seen = 0;
                    setup.line_len = 0;
                    setup.submit_owed = false;
                    armRecv(backend, setup);
                },
                .auth_recv, .publish_recv => {
                    if (op != .recv) return drop(backend, comp);
                    if (comp.recv_no_buffer) {
                        setup.submit_owed = true;
                        return;
                    }
                    if (comp.result < 0 or comp.borrowed.recvBytes() == null) {
                        if (comp.borrowed.active()) backend.inner.recycleBorrowed(comp);
                        return fail(backend, comp.failure orelse error.ControlConnectionLost);
                    }
                    if (comp.result == 0) {
                        if (comp.borrowed.active()) backend.inner.recycleBorrowed(comp);
                        return fail(backend, error.ControlConnectionLost);
                    }
                    const bytes = comp.borrowed.recvBytes().?;
                    if (@as(usize, @intCast(comp.result)) != bytes.len) {
                        backend.inner.recycleBorrowed(comp);
                        return fail(backend, error.ControlProtocolViolation);
                    }
                    const next = feed(backend, setup, bytes);
                    backend.inner.recycleBorrowed(comp);
                    switch (next catch |err| return fail(backend, err)) {
                        .read => armRecv(backend, setup),
                        .publish => armSend(backend, setup),
                        .complete => complete(backend),
                    }
                },
            }
        }

        /// A refused submission retries on the next bounded poll.
        pub fn pump(backend: *Backend) void {
            if (backend.listener.failed != null) return retireFailed(backend);
            const setup = &(backend.listener.setup orelse return);
            if (clock.nowMonotonicMs() >= setup.deadline_ms) return fail(backend, error.ControlSetupTimedOut);
            if (setup.submit_owed) rearm(backend, setup);
        }

        fn rearm(backend: *Backend, setup: *Setup) void {
            setup.submit_owed = false;
            switch (setup.stage) {
                .connecting => {},
                .auth_send, .publish_send => armSend(backend, setup),
                .auth_recv, .publish_recv => armRecv(backend, setup),
            }
        }

        fn armSend(backend: *Backend, setup: *Setup) void {
            if (backend.inner.submitSend(
                Types.setup_send_ud,
                controlFd(backend),
                setup.request[setup.request_offset..setup.request_len],
            )) |_| {
                backend.listener.inflight += 1;
            } else |_| setup.submit_owed = true;
        }

        fn armRecv(backend: *Backend, setup: *Setup) void {
            if (backend.inner.submitRecv(Types.setup_recv_ud, controlFd(backend))) |_| {
                backend.listener.inflight += 1;
            } else |_| setup.submit_owed = true;
        }

        const ReplyStep = enum { read, publish, complete };
        const ReplyError = error{ ControlReplyTooLong, ControlProtocolViolation, ControlRefused };

        /// Count the bytes before LF, including a CR, exactly as the
        /// blocking reader does. Chunk boundaries cannot change the limit.
        fn feed(backend: *Backend, setup: *Setup, bytes: []const u8) ReplyError!ReplyStep {
            var rest = bytes;
            while (rest.len != 0) {
                const n = std.mem.findScalar(u8, rest, '\n') orelse rest.len;
                if (n > setup.line.len - setup.line_len) return error.ControlReplyTooLong;
                var line = rest[0..n];
                if (setup.line_len != 0 or n == rest.len) {
                    @memcpy(setup.line[setup.line_len..][0..n], line);
                    setup.line_len += n;
                    if (n == rest.len) return .read;
                    line = setup.line[0..setup.line_len];
                    setup.line_len = 0;
                }
                rest = rest[n + 1 ..];
                const next = try consumeLine(backend, setup, onion_control.trimLineEnding(line));
                if (next != .read) {
                    // No reply to the next command can precede its send.
                    if (next == .publish and rest.len != 0) return error.ControlProtocolViolation;
                    return next;
                }
            }
            return .read;
        }

        /// A reply advances the conversation only after its borrow returns.
        fn consumeLine(backend: *Backend, setup: *Setup, line: []const u8) ReplyError!ReplyStep {
            setup.lines_seen += 1;
            if (setup.lines_seen > onion_session.max_reply_lines) return error.ControlReplyTooLong;
            const reply = onion_control.parseLine(line) catch
                return error.ControlProtocolViolation;
            if (!reply.isOk()) return error.ControlRefused;
            switch (setup.stage) {
                .auth_recv => {
                    if (reply.continuation != .end) return .read;
                    var forward_buf: [32]u8 = undefined;
                    const forward = std.mem.print(&forward_buf, "127.0.0.1:{d}", .{setup.forward_port}) catch
                        return error.ControlProtocolViolation;
                    const add = (if (config(backend).service_key.len == 0)
                        onion_control.writeAddOnionNew(&setup.request, .{ .address = forward })
                    else
                        onion_control.writeAddOnionRestore(&setup.request, config(backend).service_key, .{ .address = forward })) catch return error.ControlProtocolViolation;
                    setup.request_len = add.len;
                    setup.request_offset = 0;
                    setup.stage = .publish_send;
                    return .publish;
                },
                .publish_recv => {
                    if (reply.field()) |field| {
                        if (std.mem.eql(u8, field.key, "ServiceID")) {
                            if (field.value.len != socks5.service_id_len)
                                return error.ControlProtocolViolation;
                            socks5.checkServiceId(field.value) catch
                                return error.ControlProtocolViolation;
                            @memcpy(&setup.published.service_id, field.value);
                            setup.have_id = true;
                        } else if (std.mem.eql(u8, field.key, "PrivateKey")) {
                            if (field.value.len > setup.published.key.len)
                                return error.ControlProtocolViolation;
                            @memcpy(setup.published.key[0..field.value.len], field.value);
                            setup.published.key_len = field.value.len;
                        }
                    }
                    if (reply.continuation != .end) return .read;
                    if (!setup.have_id) return error.ControlProtocolViolation;
                    return .complete;
                },
                else => return error.ControlProtocolViolation,
            }
        }

        fn complete(backend: *Backend) void {
            const row = &backend.listener;
            row.service = row.setup.?.published;
            retireSetup(backend);
            deliver(backend);
        }

        fn fail(backend: *Backend, cause: anyerror) void {
            const row = &backend.listener;
            row.failed = cause;
            // Only an outstanding send can still borrow the request.
            const setup = &row.setup.?;
            if (row.inflight == 0 or setup.submit_owed or (setup.stage != .auth_send and setup.stage != .publish_send))
                retireSetup(backend);
            deliver(backend);
            if (row.inflight != 0) backend.inner.shutdownFd(controlFd(backend));
            retireFailed(backend);
        }

        /// The send completion releases the request. The last completion
        /// releases the listener and answers any caller waiting for close.
        fn retireFailed(backend: *Backend) void {
            if (backend.listener.inflight != 0) {
                const fd = backend.listener.control_fd orelse return;
                // tolerant: the next bounded poll retries while control_fd
                // is set. Once the last operation lands we can close directly.
                backend.inner.submitClose(Types.setup_close_ud, fd) catch return;
                backend.listener.inflight += 1;
                backend.listener.control_fd = null;
                return;
            }
            if (backend.listener.control_fd) |fd| backend.inner.closeFd(fd);
            backend.listener.control_fd = null;
            std.debug.assert(backend.listener.setup == null);
            if (backend.listener.closing) |closing| backend.ready.appendReserved(.{
                .user_data = closing.user_data,
                .result = if (closing.failure == null) 0 else -1,
                .failure = closing.failure,
            });
            if (backend.listener.fd == null) clearRow(backend);
        }

        fn deliver(backend: *Backend) void {
            const row = &backend.listener;
            const ud = row.ready_ud orelse return;
            backend.ready.appendReserved(.{
                .user_data = ud,
                .result = if (row.failed == null) 0 else -1,
                .failure = row.failed,
            });
            row.ready_ud = null;
        }

        fn drop(backend: *Backend, comp: completion.Completion) void {
            if (comp.borrowed.active()) backend.inner.recycleBorrowed(comp);
        }
    };
}
