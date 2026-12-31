//! Foreign stream providers as a completion adapter (ADR-0018).
//!
//! Each provider connection becomes a synthetic handle served by the same
//! `HintedTryIo` machine the multiplexed sidecars use. A read or write the
//! provider refuses arms a one-shot `submitPoll` on the connection's
//! readiness descriptor, and its completion raises the hint and retries. Dial
//! and listen attempts wait the same way before their finish verb runs. The
//! adapter never reads, writes, or closes a provider descriptor: every armed
//! poll is canceled and retired before the provider releases its handle.
//!
//! A provider owns its connection's bytes, so a read copies them once into a
//! buffer from this backend's shared pool and lends that buffer to the loop.
//! A write lends the loop's borrowed bytes to `try_write` for the call only.
//! The provider copies what it accepts.
//! Every other target and handle passes through to `Platform` unchanged.

const std = @import("std");

const foundation = @import("foundation");

const model = @import("model");
const completion = @import("../../completion/loop.zig");
const provider_mod = @import("provider.zig");
const carrier_failure = @import("../../carrier_failure.zig");
const state = @import("state.zig");

pub const Provider = provider_mod.Provider;
pub const CloseRecipient = provider_mod.CloseRecipient;
pub const VTable = provider_mod.VTable;
pub const Handle = provider_mod.Handle;
pub const Started = provider_mod.Started;
pub const Finished = provider_mod.Finished;
pub const AcceptFinished = provider_mod.AcceptFinished;
pub const ListenStarted = provider_mod.ListenStarted;
pub const ListenFinished = provider_mod.ListenFinished;

/// The providers a backend dials and listens through. They borrow storage
/// that outlives the backend.
pub const Options = struct {
    providers: []const Provider,
};

pub fn CompletionBackend(comptime Platform: type) type {
    comptime {
        if (!@hasDecl(Platform, "submitPoll"))
            @compileError(@typeName(Platform) ++ " must provide `submitPoll` to host foreign providers");
    }
    return struct {
        const Self = @This();
        const Namespace = completion.AdapterNamespace(Platform);
        pub const Fd = Platform.Fd;
        pub const adapter_depth = Namespace.depth;
        const State = state.Types(Platform, Namespace);
        pub const ListenerAddress = State.ListenerAddress;
        pub const ConnectTarget = State.ConnectTarget;
        pub const ListenTarget = State.ListenTarget;
        pub const listen_fd = State.listen_fd;
        pub const Op = State.Op;
        pub const Identity = State.Identity;
        const Phase = State.Phase;
        const Entry = State.Entry;
        pub const ListenerRow = State.ListenerRow;

        /// One connection's adapter row. Its provider handle is the provider's
        /// own cost.
        pub const connection_state_bytes = @sizeOf(Entry);

        const TryIoOps = struct {
            pub const Entry = Self.Entry;
            pub const holds_admission_seat = true;

            pub fn tryRead(entry: *Self.Entry, buf: []u8) completion.TryRead {
                return entry.provider.vtable.try_read(entry.provider.ctx, entry.phase.open, buf, &entry.io_failure);
            }

            pub fn tryWrite(entry: *Self.Entry, bytes: []const u8) completion.TryWrite {
                return entry.provider.vtable.try_write(entry.provider.ctx, entry.phase.open, bytes, &entry.io_failure);
            }

            pub fn closeOnFailure(_: *Self.Entry) void {}

            pub fn borrowToken(index: u32) u32 {
                return Namespace.borrowToken(index);
            }

            pub fn reserveSeats(backend: *Self, count: usize) !void {
                try backend.ready.reserve(backend.allocator, count);
            }

            pub fn publish(backend: *Self, item: completion.Completion) void {
                backend.ready.appendReserved(item);
            }
        };
        const TryIo = completion.HintedTryIo(Self, TryIoOps);
        const Listening = @import("listener.zig").Machine(Self, Namespace.borrowToken(0));

        allocator: std.mem.Allocator,
        platform: Platform,
        providers: []const Provider,
        listener: ?ListenerRow = null,
        /// The provider's exact chain when it refused the last `openListener`.
        refused_listen: ?foundation.FailureChain = null,
        /// The single external listener lends its accept report until the
        /// consumer recycles it. The next arm requires that receipt back.
        accept_report: ?foundation.FailureChain = null,
        conns: std.AutoHashMap(Fd, Entry),
        /// Each admitted connection holds one close publication here until
        /// `maybeFinish` spends it or a direct `closeFd` releases it. Its I/O
        /// seats are separate, so the first close can settle every caller
        /// without growing this queue while the platform retires its polls.
        ready: completion.ReadyQueue = .{},
        next_id: u32 = 1,
        buffer_pool: completion.BufferPool,

        /// Adopt `platform`, which this backend deinitializes from here on.
        pub fn initWithPlatform(
            allocator: std.mem.Allocator,
            options: Options,
            platform: Platform,
            read_buffers: u16,
            read_buffer_bytes: u32,
        ) !Self {
            var owned_platform = platform;
            errdefer owned_platform.deinit();
            const buffer_pool = try completion.BufferPool.init(allocator, read_buffers, read_buffer_bytes);
            return .{
                .allocator = allocator,
                .platform = owned_platform,
                .providers = options.providers,
                .conns = std.AutoHashMap(Fd, Entry).init(allocator),
                .buffer_pool = buffer_pool,
            };
        }

        /// The owning Loop closed and drained every handle first.
        pub fn deinit(self: *Self) void {
            std.debug.assert(self.conns.count() == 0 and self.listener == null and self.ready.reserved == 0);
            self.conns.deinit();
            self.platform.deinit();
            self.ready.deinit(self.allocator);
            self.buffer_pool.deinit();
        }

        pub fn tcpBackendStatus(self: *const Self) @TypeOf(self.platform.tcpBackendStatus()) {
            return self.platform.tcpBackendStatus();
        }

        /// Adapter work that completes off the caller's thread reaches this
        /// backend through a platform operation, so the platform's descriptor
        /// reports it. Work that completes synchronously waits in the ready
        /// queue for the caller's next `poll`.
        pub fn readinessFd(self: *const Self) Fd {
            return self.platform.readinessFd();
        }

        pub fn flush(self: *Self) !void {
            return self.platform.flush();
        }

        pub fn submitPoll(self: *Self, user_data: u64, fd: Fd, interest: completion.Interest) !void {
            return self.platform.submitPoll(user_data, fd, interest);
        }

        /// Whether this adapter or its platform holds work no descriptor
        /// reports, which the next `peek` can advance or surface. A held
        /// platform completion may be consumed inside the adapter instead of
        /// yielded.
        pub fn readyPending(self: *const Self) bool {
            return self.ready.len() != 0 or self.platform.readyPending();
        }

        pub fn waitBoundMs(self: *const Self, requested_ms: i32) i32 {
            return self.platform.waitBoundMs(requested_ms);
        }

        pub fn loopListenTarget(port: u16) ListenTarget {
            return .{ .platform = Platform.loopListenTarget(port) };
        }

        pub fn openListener(self: *Self, target: ListenTarget) !Fd {
            // An earlier refusal never describes this attempt.
            self.refused_listen = null;
            return switch (target) {
                .platform => |platform_target| self.platform.openListener(platform_target),
                .provider => |serve| Listening.open(self, serve),
            };
        }

        pub const listenerLocator = Listening.locator;
        pub const listenerCanonicalize = Listening.canonicalize;
        pub const listenerRestorationState = Listening.restorationState;
        pub const listenerPending = Listening.pending;
        pub const listenFailure = Listening.failure;
        pub const submitListenReady = Listening.submitReady;

        pub fn listenerAddress(self: *Self, fd: Fd) !ListenerAddress {
            if (fd == listen_fd) return .external;
            return .{ .platform = try self.platform.listenerAddress(fd) };
        }

        /// Claim the indicated source once. The transfer carries its own exact
        /// result. A connection-level report belongs to the provider separately.
        pub fn takeConnFailure(self: *Self, fd: Fd, source: completion.Completion.FailureSource) ?carrier_failure.Report {
            const entry = self.conns.getPtr(fd) orelse {
                if (comptime @hasDecl(Platform, "takeConnFailure")) return self.platform.takeConnFailure(fd, source);
                return null;
            };
            if (entry.phase != .open) return null;
            switch (source) {
                .terminal_io => {
                    const exact = entry.io_failure;
                    entry.io_failure = null;
                    return exact;
                },
                .independent => {
                    const take = entry.provider.vtable.conn_take_failure orelse return null;
                    return take(entry.provider.ctx, entry.phase.open);
                },
            }
        }

        pub fn listenerPort(address: ListenerAddress) ?u16 {
            return switch (address) {
                .platform => |platform| Platform.listenerPort(platform),
                .external => null,
            };
        }

        pub fn startDial(self: *Self, user_data: u64, target: ConnectTarget) !Fd {
            const locator = switch (target) {
                .platform => |platform_target| return self.platform.startDial(user_data, platform_target),
                .external => |locator| locator,
            };
            const provider = try self.providerFor(locator.transport);
            try self.ready.reserve(self.allocator, 2); // Dial result and connection close.
            errdefer self.ready.release(2);
            const fd = try self.reserveFd();
            try self.conns.ensureUnusedCapacity(1);
            switch (provider.vtable.start_connect(provider.ctx, locator)) {
                .ready => |handle| {
                    self.conns.putAssumeCapacity(fd, openEntry(provider, handle));
                    self.ready.appendReserved(.{ .user_data = user_data, .result = 0 });
                },
                .pending => |handle| {
                    self.conns.putAssumeCapacity(fd, .{
                        .provider = provider,
                        .phase = .{ .connecting = handle.ptr },
                        .fd = handle.fd,
                        .connect_ud = user_data,
                    });
                    const entry = self.conns.getPtr(fd).?;
                    self.platform.submitPoll(Identity.userData(.start_poll, Namespace.fdId(fd)), handle.fd, .readable) catch |err| {
                        std.debug.assert(self.conns.remove(fd));
                        provider.vtable.cancel_connect(provider.ctx, handle.ptr);
                        return err;
                    };
                    entry.start_poll = true;
                },
                .failed => |err| return err,
            }
            return fd;
        }

        pub fn applyKeepalive(self: *Self, fd: Fd, keepalive: completion.Keepalive) !void {
            if (Namespace.ownsFd(fd)) return error.OperationUnsupported;
            return self.platform.applyKeepalive(fd, keepalive);
        }

        pub fn wireFraming(self: *Self, fd: Fd) model.transport.WireFraming {
            if (Namespace.ownsFd(fd)) return .byte_stream;
            return self.platform.wireFraming(fd);
        }

        /// A provider's peer proof belongs to its profile's sealed channel,
        /// which the Host runs above this adapter.
        pub fn verifiedChannelKey(self: *Self, fd: Fd) ?[32]u8 {
            if (Namespace.ownsFd(fd)) return null;
            return self.platform.verifiedChannelKey(fd);
        }

        pub fn submitAccept(self: *Self, user_data: u64, listen: Fd) !void {
            if (!Namespace.ownsFd(listen)) return self.platform.submitAccept(user_data, listen);
            if (listen != listen_fd) return error.ListenerClosed;
            return Listening.submitAccept(self, user_data);
        }

        pub fn submitRecv(self: *Self, user_data: u64, fd: Fd) !void {
            if (!Namespace.ownsFd(fd)) return self.platform.submitRecv(user_data, fd);
            try self.requireOpen(fd);
            try TryIo.submitRecv(self, user_data, fd);
            self.armPolls(fd);
        }

        pub fn submitSend(self: *Self, user_data: u64, fd: Fd, bytes: []const u8) !void {
            if (!Namespace.ownsFd(fd)) return self.platform.submitSend(user_data, fd, bytes);
            try self.requireOpen(fd);
            try TryIo.submitSend(self, user_data, fd, bytes);
            self.armPolls(fd);
        }

        /// The read's armed poll stays armed. Its edge only raises the hint.
        pub fn submitCancel(self: *Self, cancel_user_data: u64, target_user_data: u64, fd: Fd) !void {
            if (!Namespace.ownsFd(fd))
                return self.platform.submitCancel(cancel_user_data, target_user_data, fd);
            return TryIo.submitCancel(self, cancel_user_data, target_user_data, fd);
        }

        pub fn shutdownFd(self: *Self, fd: Fd) void {
            if (!Namespace.ownsFd(fd)) self.platform.shutdownFd(fd);
        }

        pub fn finishWrites(self: *Self, fd: Fd) bool {
            if (Namespace.ownsFd(fd)) {
                const entry = self.conns.getPtr(fd) orelse return false;
                if (entry.closing or entry.phase != .open) return false;
                const finish = entry.provider.vtable.finish_writes orelse return false;
                return finish(entry.provider.ctx, entry.phase.open);
            }
            if (@hasDecl(Platform, "finishWrites")) return self.platform.finishWrites(fd);
            return false;
        }

        /// The completion `result` of an awaited close: the row is quiet and
        /// its provider close waits for `claimClose`.
        pub const close_claimable: i32 = 1;

        /// Whether `fd` is a provider connection whose close result can reach
        /// a waiting caller. A platform descriptor, the listener, and a
        /// provider whose `conn_close` is `plain` keep `submitClose`.
        pub fn awaitsClose(self: *const Self, fd: Fd) bool {
            if (!Namespace.ownsFd(fd) or fd == listen_fd) return false;
            const entry = self.conns.getPtr(fd) orelse return false;
            return entry.phase == .open and entry.provider.vtable.conn_close == .reporting;
        }

        /// `submitClose` for a connection `awaitsClose` accepted: once the row
        /// is quiet the close completion carries `close_claimable` and the
        /// provider handle stays open until `claimClose` or `settleNoWait`.
        pub fn submitCloseAwaited(self: *Self, user_data: u64, fd: Fd) !void {
            std.debug.assert(self.awaitsClose(fd));
            return self.closeRow(user_data, fd, true);
        }

        /// Release the provider handle of a claimable row and return the
        /// teardown failure. Runs the provider's close once and removes the row.
        pub fn claimClose(self: *Self, fd: Fd) ?carrier_failure.Report {
            const entry = self.conns.getPtr(fd).?;
            std.debug.assert(entry.close_phase == .claimable);
            const provider = entry.provider;
            const handle = entry.phase.open;
            std.debug.assert(self.conns.remove(fd));
            return provider.vtable.closeToCaller(provider.ctx, handle);
        }

        /// The waiting caller is gone. A row still draining finishes through
        /// the ordinary no-wait close when it is quiet. A claimable row is
        /// closed now, and the provider delivers the result to its sink.
        pub fn settleNoWait(self: *Self, fd: Fd) void {
            const entry = self.conns.getPtr(fd) orelse return;
            const was = entry.close_phase;
            entry.close_phase = .sink;
            if (was != .claimable) return;
            const provider = entry.provider;
            const handle = entry.phase.open;
            std.debug.assert(self.conns.remove(fd));
            provider.vtable.closeToSink(provider.ctx, handle);
        }

        /// Settle every seat, retire the row's armed polls, then release the
        /// provider handle and publish the close.
        pub fn submitClose(self: *Self, user_data: u64, fd: Fd) !void {
            if (!Namespace.ownsFd(fd)) return self.platform.submitClose(user_data, fd);
            return self.closeRow(user_data, fd, false);
        }

        fn closeRow(self: *Self, user_data: u64, fd: Fd, awaited: bool) !void {
            if (fd == listen_fd) return Listening.close(self, user_data);
            const entry = self.conns.getPtr(fd) orelse {
                try self.ready.reserve(self.allocator, 1);
                self.ready.appendReserved(.{ .user_data = user_data, .result = 0 });
                return;
            };
            if (entry.closing) return error.AlreadyClosing;
            if (entry.connect_ud) |ud| self.ready.appendReserved(.{ .user_data = ud, .result = -1 });
            if (entry.pending.read_ud) |ud| self.ready.appendReserved(.{ .user_data = ud, .result = -1 });
            if (entry.pending.write_ud) |ud| self.ready.appendReserved(.{ .user_data = ud, .result = -1 });
            entry.connect_ud = null;
            entry.pending = .{};
            entry.close_ud = user_data;
            entry.close_phase = if (awaited) .awaited else .sink;
            self.beginClose(fd, entry);
        }

        /// An owned row's pending operations go with it.
        pub fn closeCompletesArmed(self: *const Self, fd: Fd) bool {
            if (!Namespace.ownsFd(fd)) return self.platform.closeCompletesArmed(fd);
            return false;
        }

        /// Release a handle the loop no longer waits on.
        pub fn closeFd(self: *Self, fd: Fd) void {
            if (!Namespace.ownsFd(fd)) return self.platform.closeFd(fd);
            if (fd == listen_fd) return Listening.release(self);
            const entry = self.conns.getPtr(fd) orelse return;
            std.debug.assert(entry.connect_ud == null and entry.pending.read_ud == null and entry.pending.write_ud == null);
            if (!entry.closing) {
                self.ready.release(1);
                self.beginClose(fd, entry);
            }
        }

        pub fn recycleBorrowed(self: *Self, comp: completion.Completion) void {
            if (Namespace.ownsBorrowToken(comp.borrowed.token)) {
                if (comp.borrowed.kind == .failure) {
                    self.accept_report = null;
                } else self.buffer_pool.release(@intCast(Namespace.borrowTokenPayload(comp.borrowed.token)));
            } else {
                self.platform.recycleBorrowed(comp);
            }
        }

        pub fn poll(self: *Self, out: []completion.Completion, timeout_ms: i32) !usize {
            return collect(self, out, timeout_ms);
        }

        pub fn peek(self: *Self, out: []completion.Completion) !usize {
            return collect(self, out, null);
        }

        /// `wait_ms` null reaps what the platform already completed and
        /// submits nothing. Each internal completion publishes at most one
        /// record per seat its row reserved, so the pass needs no room of
        /// its own.
        fn collect(self: *Self, out: []completion.Completion, wait_ms: ?i32) !usize {
            if (self.idle()) return completion.passThrough(&self.platform, out, wait_ms);
            const owed = self.ready.drain(out);
            const room = out[owed..];
            const count = if (wait_ms) |timeout_ms|
                try self.platform.poll(room, if (owed > 0) 0 else timeout_ms)
            else
                try self.platform.peek(room);
            const kept = try completion.keepForeign(room, count, Self, self);
            return owed + kept + self.ready.drain(room[kept..]);
        }

        /// Nothing open, armed, or owed. Every completion this adapter owns
        /// belongs to a connection or the listener, and a row leaves its
        /// table only once nothing of its own is in flight, so with both
        /// empty the pass is the platform's alone.
        fn idle(self: *const Self) bool {
            return self.conns.count() == 0 and self.listener == null and self.ready.len() == 0;
        }

        pub fn ownsCompletion(user_data: u64) bool {
            return Identity.owns(user_data);
        }

        pub fn dispatchOwned(self: *Self, comp: completion.Completion) error{}!void {
            self.dispatch(comp);
        }

        fn dispatch(self: *Self, comp: completion.Completion) void {
            const id = Identity.id(comp.user_data);
            const op = Identity.op(comp.user_data);
            if (id == 0) return Listening.dispatch(self, op, comp);
            const fd = Namespace.fdFromId(id) catch unreachable;
            const entry = self.conns.getPtr(fd) orelse unreachable;
            switch (op) {
                .cancel => entry.cancels -= 1,
                .read_poll => {
                    entry.read_poll = false;
                    if (!entry.closing) self.edge(entry, comp, .read);
                },
                .write_poll => {
                    entry.write_poll = false;
                    if (!entry.closing) self.edge(entry, comp, .write);
                },
                .start_poll => {
                    entry.start_poll = false;
                    if (!entry.closing) self.finishConnect(entry);
                },
            }
            if (entry.closing) return self.maybeFinish(fd, entry);
            self.armPolls(fd);
        }

        fn edge(self: *Self, entry: *Entry, comp: completion.Completion, direction: enum { read, write }) void {
            if (comp.result < 0) return TryIo.failOpenConnection(self, entry, comp.failure orelse error.ReadinessFailed);
            switch (direction) {
                .read => {
                    entry.pending.readable_hint = true;
                    TryIo.completeRecv(self, entry);
                },
                .write => TryIo.completeSend(self, entry),
            }
        }

        fn finishConnect(self: *Self, entry: *Entry) void {
            const ud = entry.connect_ud.?;
            entry.connect_ud = null;
            const attempt = entry.phase.connecting;
            switch (entry.provider.vtable.finish_connect(entry.provider.ctx, attempt)) {
                .ready => |handle| {
                    entry.* = openEntry(entry.provider, handle);
                    self.ready.appendReserved(.{ .user_data = ud, .result = 0 });
                },
                .failed => |err| {
                    entry.phase = .failed;
                    self.ready.appendReserved(.{ .user_data = ud, .result = -1, .failure = err });
                },
            }
        }

        /// Arm a poll for a parked read with no hint and for a parked write.
        fn armPolls(self: *Self, fd: Fd) void {
            const entry = self.conns.getPtr(fd) orelse return;
            if (entry.closing or entry.phase != .open or entry.pending.terminal_failure != null) return;
            const id = Namespace.fdId(fd);
            if (entry.pending.read_ud != null and !entry.pending.readable_hint and !entry.read_poll) {
                self.platform.submitPoll(Identity.userData(.read_poll, id), entry.fd, .readable) catch |err|
                    return TryIo.failOpenConnection(self, entry, err);
                entry.read_poll = true;
            }
            if (entry.pending.write_ud != null and !entry.write_poll) {
                self.platform.submitPoll(Identity.userData(.write_poll, id), entry.fd, .writable) catch |err|
                    return TryIo.failOpenConnection(self, entry, err);
                entry.write_poll = true;
            }
        }

        fn beginClose(self: *Self, fd: Fd, entry: *Entry) void {
            entry.closing = true;
            const id = Namespace.fdId(fd);
            inline for (.{ .{ "read_poll", Op.read_poll }, .{ "write_poll", Op.write_poll }, .{ "start_poll", Op.start_poll } }) |armed| {
                if (@field(entry, armed[0])) self.cancelPoll(&entry.cancels, Identity.userData(armed[1], id), entry.fd);
            }
            self.maybeFinish(fd, entry);
        }

        /// A refused cancel leaves the poll armed. Its completion still
        /// retires the row once the descriptor turns ready.
        pub fn cancelPoll(self: *Self, cancels: *u2, target: u64, fd: i32) void {
            const id = Identity.id(target);
            // tolerant: the armed poll still completes on its own edge.
            self.platform.submitCancel(Identity.userData(.cancel, id), target, fd) catch return;
            cancels.* += 1;
        }

        fn maybeFinish(self: *Self, fd: Fd, entry: *Entry) void {
            if (!entry.quiet() or entry.close_phase == .claimable) return;
            const provider = entry.provider;
            if (entry.close_phase == .awaited) {
                // Only an open row awaits: the close completion tells the
                // caller the result can be claimed, in the row's close seat.
                std.debug.assert(entry.phase == .open and entry.close_ud != null);
                entry.close_phase = .claimable;
                self.ready.appendReserved(.{ .user_data = entry.close_ud.?, .result = close_claimable });
                return;
            }
            switch (entry.phase) {
                .open => |conn| provider.vtable.closeToSink(provider.ctx, conn),
                .connecting => |attempt| provider.vtable.cancel_connect(provider.ctx, attempt),
                .failed => {},
            }
            const close_ud = entry.close_ud;
            std.debug.assert(self.conns.remove(fd));
            if (close_ud) |ud| self.ready.appendReserved(.{ .user_data = ud, .result = 0 });
        }

        fn requireOpen(self: *Self, fd: Fd) !void {
            const entry = self.conns.getPtr(fd) orelse return error.ConnectionLost;
            if (entry.closing or entry.phase != .open) return error.ConnectionLost;
        }

        pub fn openEntry(provider: *const Provider, handle: provider_mod.Handle) Entry {
            return .{
                .provider = provider,
                .phase = .{ .open = handle.ptr },
                .fd = handle.fd,
                .pending = .{},
            };
        }

        pub fn providerFor(self: *const Self, transport: []const u8) !*const Provider {
            for (self.providers) |*provider|
                if (std.mem.eql(u8, provider.transport, transport)) return provider;
            return error.UnknownTransport;
        }

        pub fn reserveFd(self: *Self) !Fd {
            if (self.next_id == 0 or self.next_id > Namespace.max_fd_id) return error.OutOfFds;
            const id = self.next_id;
            self.next_id += 1;
            return Namespace.fdFromId(id);
        }
    };
}

/// Resolve every transport `InnerResolver` does not know to a foreign
/// provider dial. The backend refuses a symbol no provider serves.
pub const ResidentPolicy = @import("resident_policy.zig").ResidentPolicy;
pub const PlatformRefused = @import("resident_policy.zig").PlatformRefused;

pub fn DialResolver(comptime Backend: type, comptime InnerResolver: type) type {
    return struct {
        pub fn resolve(locator: model.PeerLocator) !Backend.ConnectTarget {
            const inner = InnerResolver.resolve(locator) catch |err| {
                if (err == error.UnknownTransport) return .{ .external = locator };
                return err;
            };
            return .{ .platform = inner };
        }
    };
}
