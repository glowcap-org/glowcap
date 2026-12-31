//! A completion backend as a multiplexed resident (ADR-0018).
//!
//! `driver.HostRuntime` hosts multiplexed transports through
//! `MultiplexedResident`: one readiness descriptor, drained records over
//! stable connection ids, and nonblocking per-connection I/O. A completion
//! backend has the same shape, so this adapter lets stream transports join
//! the runtime through the machinery it already owns for iroh and WebRTC,
//! with no per-connection read buffer.
//!
//! The descriptor is the platform backend's own, and it reports what the
//! kernel holds. Each verb ends with a nonblocking `poll` that turns
//! completions into records, because an adapter may complete an operation
//! synchronously into its ready queue where no descriptor reports it. A
//! record reaped that way waits in the resident, which answers the contract's
//! `ready_pending` query, and the runtime services it before it parks
//! (ADR-0019).
//!
//! Reads keep one completed receive per connection and lend it through the
//! contract's borrowed-read group, so the runtime feeds the core from the pool
//! buffer, which returns before the next receive is armed. `try_read` copies
//! the same receive out for a caller that needs its own buffer.
//!
//! Writes copy into a two-buffer staging queue bounded by
//! `Options.send_window_bytes`, because the contract hands the bytes over on
//! return while the backend borrows a send until it completes. A connection
//! returns a successfully drained buffer to a resident-wide spare list of at
//! most `Options.spare_send_buffers`, each no larger than `Options.spare_send_bytes`.
//! A failed send keeps its submitted buffer until the connection retires:
//! an inner transport may still borrow it. New writes take a spare when
//! available and allocate when the spares run out. A message-framed
//! backend (WebRTC) sends each submit as one packet, so its connections stage
//! whole packets, one behind the send in flight, and never merge or split one.

const std = @import("std");

const foundation = @import("foundation");
const completion = @import("completion/loop.zig");
const carrier_failure = @import("carrier_failure.zig");
const resident_mod = @import("multiplexed_resident.zig");
const failures = @import("completion_resident/failures.zig");
const completions = @import("completion_resident/completions.zig");
const teardown = @import("completion_resident/teardown.zig");
const listening = @import("completion_resident/listening.zig");
const dialing = @import("completion_resident/dialing.zig");

const MultiplexedResident = resident_mod.MultiplexedResident;
const ReadyEvent = resident_mod.ReadyEvent;
const crypto = @import("crypto");
pub const userData = completions.userData;
pub const acceptRefusalPersists = completions.acceptRefusalPersists;

pub const Options = struct {
    /// Bytes one connection may hold between `try_write` and the backend.
    send_window_bytes: usize = 64 << 10,
    /// Drained staging buffers the resident keeps for reuse across all its
    /// connections.
    spare_send_buffers: usize = 64,
    /// The largest drained buffer kept as a spare. A larger one is freed.
    spare_send_bytes: usize = 16 << 10,
};

/// `Backend` is a completion backend with `readyPending(*const Backend)
/// bool`, which `ready_pending` calls. It reports, with no peek, sleep, I/O,
/// allocation, lock, or callback, whether the backend holds work no
/// descriptor reports: a completion held in user space, or a fault deferred
/// for the next `peek`. The next nonblocking drain can advance or surface that
/// work, though an adapter may consume a held completion internally instead
/// of yielding it. An adapter answers for its own queue, then asks the backend
/// it wraps. A backend holding nothing returns false. Only this generic
/// resident needs the method, and a `completion.Loop` backend does not.
///
/// A backend may provide `takeConnFailure(fd, source: completion.Completion.FailureSource) ?carrier_failure.Report`.
/// A successful take consumes its report. The origin ties a terminal I/O
/// report to the connection's marked completions, even before dispatch.
/// An independent report adds a distinct cause. An operation-specific
/// failure can lend its detail with that operation's completion. An awaited
/// close can refine a pending write with a marked sibling it dispatches
/// during its bounded nonblocking reap before the claim. To guarantee exact
/// detail regardless of dispatch order, lend it with the first marked
/// completion or retain it for the synchronous take before publication.
///
/// `Policy` binds the backend to transport symbols:
///
///   * `resolve(locator) !Backend.ConnectTarget`, the dial resolver.
///   * `listenTarget(backend, transport, config) !Backend.ListenTarget`,
///     refusing a designator the backend cannot serve exactly.
///   * `localLocator(backend, fd, transport, identity, allocator)
///     !model.PeerLocator`, the dialable locator of an open listener, owned
///     by `allocator`.
///   * `canonicalizeLocator(backend, fd, transport, identity, allocator,
///     candidate) !model.PeerLocator`, the validated form of a locator the
///     listener on `fd` may advertise instead, owned by `allocator`.
///   * optionally, `restorationState(backend, fd, out)
///     netlayer.ListenerRestorationOutcome`, the opaque state that restores
///     the listener on `fd`. A policy without it restores nothing.
///
/// `identity` is the listen config's: the durable name of the Host the
/// listener serves, which a key-designated profile publishes.
pub fn Resident(comptime Backend: type, comptime Policy: type) type {
    return struct {
        const Self = @This();
        pub const Fd = Backend.Fd;
        /// The completion machine, public for white-box tests that hand the
        /// resident a kernel verdict no loopback socket can be made to
        /// produce (an accept refused for descriptor quota).
        pub const Completions = completions.Machine(Self);
        const armRecv = Completions.armRecv;
        const startSend = Completions.startSend;
        pub const armAccept = Completions.armAccept;
        pub const pump = Completions.pump;
        const retireIfQuiet = Completions.retireIfQuiet;
        const recycle = Completions.recycle;
        const forgetStarved = Completions.forgetStarved;
        const beforeWait = Completions.beforeWait;
        const queueSend = Completions.queueSend;
        const submitQueued = Completions.submitQueued;
        pub const latch = Completions.latch;

        pub const Recv = union(enum) {
            idle,
            /// The re-arm waits in `recv_queue` for the `beforeWait` that
            /// precedes a park.
            queued,
            armed,
            /// A marked failure lent by an ignored read while its sibling
            /// send drains. Only that send can confirm the shared cause.
            draining_failure: completion.Completion,
            /// The pool buffer that waits for `try_read`, and how much of it
            /// has been read.
            holding: struct { comp: completion.Completion, offset: usize },
            starved,
            eof,
            failed,
        };

        pub const Conn = struct {
            fd: Fd,
            recv: Recv = .idle,
            /// The backend borrows `front`. After a failed send the row
            /// keeps its allocation through physical close. Writes append to `back`.
            front: std.ArrayList(u8) = .empty,
            back: std.ArrayList(u8) = .empty,
            /// End of the sent prefix, or the whole front after a failed send.
            sent: usize = 0,
            send: enum {
                idle,
                /// Staged bytes wait in `send_queue` for the next `beforeWait`.
                queued,
                armed,
            } = .idle,
            /// A refused `try_write` owes an `ev_writable` record.
            owes_writable: bool = false,
            /// The first two scalar causes, populated in order by `failures`.
            failure_causes: [2]?anyerror = .{ null, null },
            failures: failures.Pending = .{},
            /// A draining row sends the previously admitted bytes. An
            /// outstanding read can still complete and lend a shared failure
            /// to that send. The runtime can no longer read from this row.
            /// A closing row waits for the backend to retire its operations.
            /// After a terminal frame, discarding keeps just the receive
            /// side alive until EOF or the runtime's close deadline.
            close: enum { open, draining, sending_abort, discarding, closing } = .open,

            /// Completions the backend still owes this row.
            inflight: u8 = 0,
            /// A refused close took this row's armed operations with the
            /// descriptor, so `inflight` never reaches zero.
            stranded: bool = false,
            /// Holds one `records` seat (`close_seats`) for the `ev_closed`
            /// that says the provider's close can be claimed. Set at
            /// adoption on a connection whose backend `awaitsClose`, and
            /// given back exactly once: by that record, or with the row.
            close_seat: bool = false,
            /// An awaiting caller's close: `awaited` while the backend still
            /// holds borrows or the provider handle, `claimable` once the
            /// backend reported the handle quiet and the next `awaited`
            /// `conn_close` returns its result.
            close_wait: enum { none, awaited, claimable } = .none,

            pub fn draining(self: *const Conn) bool {
                return self.close == .draining or self.close == .sending_abort;
            }

            pub fn receiving(self: *const Conn) bool {
                return self.close == .open or self.close == .discarding;
            }
        };

        /// Held per open connection, beside the map's key and metadata.
        pub const connection_state_bytes = @sizeOf(Conn);

        pub const Dial = struct {
            fd: Fd,
            /// Cancellation joins the connect and close in either order.
            /// Its optional close failure is claimable when inflight reaches zero.
            state: union(enum) { connecting, connected, failed: anyerror, cancelling: ?anyerror },
            inflight: u8 = 1,
            /// As `Conn.stranded`.
            stranded: bool = false,
        };

        /// Accepted sockets a listener holds for the runtime to claim before
        /// it stops accepting. The kernel's listen backlog holds arrivals past
        /// this, so a flood of connections costs this many descriptors per
        /// listener and no more until the runtime claims one.
        pub const max_unclaimed_accepts: usize = 64;

        /// Completions name a listener by `token`, minted here and never
        /// reused, so a stopped listener's late accept cannot reach a later
        /// listener that the runtime gave the same route.
        pub const Listener = struct {
            token: usize,
            route: usize,
            fd: Fd,
            identity: ?crypto.DurableName,
            accepted: std.Deque(Fd) = .empty,
            accept_armed: bool = false,
            /// A failed accept follows earlier queued connections. Claiming
            /// an arrival failure re-arms the listener. A listener failure
            /// stops it so it cannot spin on the same outstanding arrival.
            accept_failure: ?union(enum) { arrival: foundation.FailureChain, listener: foundation.FailureChain } = null,
            /// The allocator refused the re-arm of an admitted listener. The
            /// runtime's paced retry (`memory_retry`) owns the next attempt,
            /// and an ordinary claim or completion skips this listener.
            rearm_owed: bool = false,
            /// A backend listener still finishing its setup reports here.
            setup: union(enum) { ready, pending, failed: anyerror } = .ready,
        };

        allocator: std.mem.Allocator,
        backend: Backend,
        options: Options,
        /// Records reaped from the kernel and not yet handed to the runtime.
        /// `ready_pending` reports them, because no descriptor does. It also
        /// reports work the backend still holds, which the next pump advances
        /// or surfaces.
        records: std.Deque(ReadyEvent) = .empty,
        /// Connections whose flushed batch starts at the next `beforeWait`.
        /// Bounded by the connections with staged bytes. Capacity is kept.
        send_queue: std.ArrayList(usize) = .empty,
        /// Connections whose receive re-arms at the `beforeWait` that
        /// precedes a park. Bounded by the open connections. Capacity is kept.
        recv_queue: std.ArrayList(usize) = .empty,
        /// Descriptors whose readiness wakes the park, armed as it begins.
        watches: std.ArrayList(completions.Watch) = .empty,
        conns: foundation.identity_hash.Map(usize, Conn) = .empty,
        dials: foundation.identity_hash.Map(usize, Dial) = .empty,
        listeners: foundation.identity_hash.Map(usize, *Listener) = .empty,
        starved: std.ArrayList(usize) = .empty,
        spare_sends: std.ArrayList(std.ArrayList(u8)) = .empty,
        next_conn: usize = 1,
        next_listener: usize = 1,
        /// Listener closes the backend still owes. A stopped listener's row
        /// is gone, but its descriptor is not released until this settles.
        closing_listeners: usize = 0,
        /// Listen-ready waits the backend still owes.
        listen_waits: usize = 0,
        failure: ?anyerror = null,
        /// A refused close whose descriptor took armed operations with it:
        /// they complete nowhere, so the row counting them never retires and
        /// `closeAndDrain` returns this cause once only such rows owe, instead
        /// of waiting out its bound. The first cause wins.
        stranded: ?anyerror = null,
        /// Armed accepts. Each holds one `records` seat and one `accepted`
        /// slot reserved before the submit, so its completion cannot fail to
        /// record. `accept_seats` and `close_seats` together are the seats
        /// `records.buffer.len` keeps free beyond `records.len`.
        accept_seats: usize = 0,
        /// Open connections that hold a `close_seat`. Each one's `ev_closed`
        /// record has its room reserved the same way an armed accept's does.
        close_seats: usize = 0,
        /// Listeners with `rearm_owed` set.
        rearm_owed_count: usize = 0,
        /// Structured failures a backend lent with a failed completion, kept
        /// until the runtime claims them. Only failed rows have an entry.
        conn_failures: foundation.identity_hash.Map(usize, carrier_failure.Report) = .empty,
        dial_failures: foundation.identity_hash.Map(usize, foundation.FailureChain) = .empty,

        /// Ownership of `backend` transfers on entry, including every error
        /// path.
        pub fn init(allocator: std.mem.Allocator, backend: Backend, options: Options) !Self {
            var owned = backend;
            errdefer owned.deinit();
            var spare_sends: std.ArrayList(std.ArrayList(u8)) = .empty;
            try spare_sends.ensureTotalCapacityPrecise(allocator, options.spare_send_buffers);
            errdefer spare_sends.deinit(allocator);
            return .{
                .allocator = allocator,
                .backend = owned,
                .options = options,
                .spare_sends = spare_sends,
            };
        }

        /// Close whatever is still open and retire every operation the
        /// backend still owes, waiting at most `timeout_ms`. Fallible and
        /// retryable, as `completion.Loop.closeAndDrain` is. `deinit` requires
        /// it to have succeeded, because an owed operation may still borrow a
        /// connection's staging.
        const Teardown = teardown.Machine(Self);
        pub const closeAndDrain = Teardown.closeAndDrain;

        /// After a successful `closeAndDrain`.
        pub fn deinit(self: *Self) void {
            std.debug.assert(self.drained());
            self.records.deinit(self.allocator);
            self.send_queue.deinit(self.allocator);
            self.recv_queue.deinit(self.allocator);
            self.watches.deinit(self.allocator);
            self.conns.deinit(self.allocator);
            self.dials.deinit(self.allocator);
            self.conn_failures.deinit(self.allocator);
            self.dial_failures.deinit(self.allocator);
            self.listeners.deinit(self.allocator);
            self.starved.deinit(self.allocator);
            for (self.spare_sends.items) |*spare| spare.deinit(self.allocator);
            self.spare_sends.deinit(self.allocator);
            self.backend.deinit();
        }

        pub fn drained(self: *const Self) bool {
            return self.conns.count() == 0 and self.dials.count() == 0 and
                self.listeners.count() == 0 and self.closing_listeners == 0 and self.listen_waits == 0;
        }

        pub fn resident(self: *Self) MultiplexedResident {
            return .{ .ctx = self, .vtable = &vtable };
        }

        const vtable = MultiplexedResident.VTable{
            .readiness_fd = readinessFd,
            .ready_pending = readyPending,
            .before_wait = beforeWaitVerb,
            .reap = reapVerb,
            .wait_bound_ms = waitBoundMs,
            .park = parkVerb,
            .watch = watchVerb,
            .memory_retry = .{ .owes = Completions.owesRearm, .retry = Completions.retryRearms },
            .drain_ready = drainReady,
            .try_read = tryRead,
            .borrowed_read = .{ .lend = lend, .release = release },
            .try_write = tryWrite,
            .flush_writes = flushWrites,
            .take_failure = takeFailure,
            .conn_close = connClose,
            .conn_abort = connAbort,
            .conn_remote_key = connRemoteKey,
            .dial = .{
                .start_connect = Dialing.startConnect,
                .finish_connect = Dialing.finishConnect,
                .cancel_connect = Dialing.cancelConnect,
            },
            .listen = .{
                .listen = Listening.listen,
                .completion = if (Listening.can_pend) .{ .finish = Listening.finish, .cancel = Listening.cancel } else null,
                .local_locator = Listening.localLocator,
                .canonicalize_locator = Listening.canonicalizeLocator,
                .restoration_state = if (@hasDecl(Policy, "restorationState")) Listening.restorationState else null,
                .finish_accept = Listening.finishAccept,
                .stop_listen = Listening.stopListen,
            },
        };

        fn of(ctx: *anyopaque) *Self {
            return @ptrCast(@alignCast(ctx));
        }

        /// An adapter that retries on a timer bounds the runtime's wait.
        fn waitBoundMs(ctx: *anyopaque, requested_ms: i32) i32 {
            return of(ctx).backend.waitBoundMs(requested_ms);
        }

        fn readinessFd(ctx: *anyopaque) i32 {
            return of(ctx).backend.readinessFd();
        }

        /// Records wait, a failure the runtime must take at `drain_ready`, or
        /// the backend holds work the next drain can advance or surface. That
        /// work may end in no record. Records and the failure answer first.
        fn readyPending(ctx: *anyopaque) bool {
            const self = of(ctx);
            return self.records.len != 0 or self.failure != null or self.backend.readyPending();
        }

        fn beforeWaitVerb(ctx: *anyopaque, after: resident_mod.AfterTurn) void {
            // Writes made during a turn are only queued. They go to the kernel
            // in one submit when the runtime is about to wait (ADR-0060). A
            // receive re-arm waits for the same moment (ADR-0060).
            of(ctx).beforeWait(after);
        }

        fn reapVerb(ctx: *anyopaque) void {
            of(ctx).pump();
        }

        fn parkVerb(ctx: *anyopaque, timeout_ms: i32) MultiplexedResident.Park {
            return Completions.park(of(ctx), timeout_ms);
        }

        fn watchVerb(ctx: *anyopaque, fd: i32) error{OutOfMemory}!void {
            return Completions.watch(of(ctx), fd);
        }

        fn drainReady(ctx: *anyopaque, out: []ReadyEvent) resident_mod.ContractError!usize {
            const self = of(ctx);
            self.pump();
            if (self.failure != null) return error.ProviderContract;
            // A batch occupies at most two spans of the ring. Copy only
            // what the caller takes, leaving every later event in place.
            const records = &self.records;
            const count = @min(out.len, records.len);
            if (count == 0) return 0;
            const tail = records.buffer[records.head..];
            const first = @min(count, tail.len);
            @memcpy(out[0..first], tail[0..first]);
            if (count > first) @memcpy(out[first..count], records.buffer[0 .. count - first]);
            records.len -= count;
            records.head = if (count >= tail.len) count - tail.len else records.head + count;
            return count;
        }

        /// Accept and close completions must always fit after admission.
        pub fn ensureRecord(self: *Self) !void {
            try self.records.ensureUnusedCapacity(self.allocator, self.accept_seats + self.close_seats + 1);
        }

        fn tryRead(ctx: *anyopaque, id: usize, buf: []u8) isize {
            const self = of(ctx);
            const conn = self.conns.getPtr(id) orelse return -1;
            if (conn.close != .open) return -1;
            // Turn waiting completions into held bytes before answering, as
            // `lend` does, so a receive that landed since the last pump is
            // copied now instead of costing one would-block turn.
            if (conn.recv != .holding) self.pump();
            switch (conn.recv) {
                .holding => |*held| {
                    const bytes = held.comp.borrowed.recvBytes().?;
                    const n = @min(buf.len, bytes.len - held.offset);
                    @memcpy(buf[0..n], bytes[held.offset..][0..n]);
                    held.offset += n;
                    if (held.offset == bytes.len) {
                        const spent = held.comp;
                        conn.recv = .idle;
                        self.recycle(spent);
                        self.armRecv(id, conn);
                    }
                    return @intCast(n);
                },
                .eof => return 0,
                .failed => return -1,
                .idle => {
                    self.armRecv(id, conn);
                    return resident_mod.would_block;
                },
                .draining_failure => unreachable, // a draining connection admits no reads
                .queued, .armed, .starved => return resident_mod.would_block,
            }
        }

        fn lend(ctx: *anyopaque, id: usize) resident_mod.borrowed_read.Lend {
            const self = of(ctx);
            const conn = self.conns.getPtr(id) orelse return .dead;
            if (conn.close != .open) return .dead;
            // Turn waiting completions into held bytes before answering.
            if (conn.recv != .holding) self.pump();
            switch (conn.recv) {
                .holding => |held| return .{ .bytes = held.comp.borrowed.recvBytes().?[held.offset..] },
                .eof => return .end_of_stream,
                .failed => return .dead,
                .idle => {
                    self.armRecv(id, conn);
                    return .would_block;
                },
                .draining_failure => unreachable, // a draining connection admits no reads
                .queued, .armed, .starved => return .would_block,
            }
        }

        fn release(ctx: *anyopaque, id: usize) void {
            const self = of(ctx);
            const conn = self.conns.getPtr(id) orelse return;
            if (conn.close != .open or conn.recv != .holding) return;
            const spent = conn.recv.holding.comp;
            conn.recv = .idle;
            self.recycle(spent);
            self.armRecv(id, conn);
        }

        fn tryWrite(ctx: *anyopaque, id: usize, bytes: []const u8) isize {
            const self = of(ctx);
            const conn = self.conns.getPtr(id) orelse return -1;
            if (conn.failures.write != .open or conn.close != .open) return -1;
            if (self.backend.wireFraming(conn.fd) == .message) return self.stagePacket(id, conn, bytes);
            const queued = conn.front.items.len - conn.sent + conn.back.items.len;
            const room = self.options.send_window_bytes -| queued;
            const take = @min(room, bytes.len);
            if (take == 0) {
                conn.owes_writable = true;
                return resident_mod.would_block;
            }
            if (conn.back.capacity == 0) conn.back = self.spare_sends.pop() orelse .empty;
            // Staging that cannot grow fails the connection with its cause:
            // a would-block here owes an `ev_writable` that only a send
            // completion records, so an idle connection would stall.
            conn.back.appendSlice(self.allocator, bytes[0..take]) catch |err| {
                failures.writeFailed(self, id, conn, err, null);
                return -1;
            };
            // The batch starts at `flushWrites` and leaves at `beforeWait`.
            return @intCast(take);
        }

        /// A message-framed backend sends each submit as one packet, so a
        /// packet is staged whole and at most one waits behind the send in
        /// flight: `startSend` then always submits exactly one packet. The
        /// window does not split a packet. The frame cap already bounds it.
        fn stagePacket(self: *Self, id: usize, conn: *Conn, bytes: []const u8) isize {
            if (conn.back.items.len != 0) {
                conn.owes_writable = true;
                return resident_mod.would_block;
            }
            if (conn.back.capacity == 0) conn.back = self.spare_sends.pop() orelse .empty;
            conn.back.appendSlice(self.allocator, bytes) catch |err| {
                failures.writeFailed(self, id, conn, err, null);
                return -1;
            };
            return @intCast(bytes.len);
        }

        fn flushWrites(ctx: *anyopaque, id: usize) void {
            const self = of(ctx);
            // This only queues the send for this connection. The kernel gets
            // it in the next submit, the one `beforeWait` makes before the
            // runtime parks, so a turn's writes leave together.
            const conn = self.conns.getPtr(id) orelse return;
            self.queueSend(id, conn);
        }

        fn takeFailure(ctx: *anyopaque, id: usize) ?carrier_failure.Report {
            const self = of(ctx);
            const conn = self.conns.getPtr(id) orelse return null;
            return failures.claim(self, id, conn);
        }

        /// The runtime's claim on the connection ends here. The row lives on,
        /// out of reach of every verb, until the backend retires the
        /// operations that borrow its staging.
        fn connClose(ctx: *anyopaque, id: usize, mode: resident_mod.CloseMode) resident_mod.TeardownOutcome {
            return Teardown.connClose(of(ctx), id, mode);
        }

        /// Drop the connection now, whatever `connClose` was still sending.
        fn connAbort(ctx: *anyopaque, id: usize, mode: resident_mod.CloseMode) resident_mod.TeardownOutcome {
            return Teardown.connAbort(of(ctx), id, mode);
        }

        fn connRemoteKey(ctx: *anyopaque, id: usize) resident_mod.ContractError!?crypto.PeerKey {
            const self = of(ctx);
            const conn = self.conns.getPtr(id) orelse return null;
            const key = self.backend.verifiedChannelKey(conn.fd) orelse return null;
            return crypto.PeerKey.fromBytes(key);
        }

        const Dialing = dialing.Machine(Self, Policy);

        const Listening = listening.Machine(Self, Policy);
        pub const stopListen = Listening.stopListen;

        /// Whether a connection of this backend can have its provider's close
        /// result claimed after the close is submitted. Only a backend that
        /// declares `awaitsClose` answers yes, and only for the connections it
        /// names: a platform descriptor behind the same backend does not.
        fn awaitsClose(self: *const Self, fd: Fd) bool {
            if (comptime !@hasDecl(Backend, "awaitsClose")) return false;
            return self.backend.awaitsClose(fd);
        }

        /// Admit connection `fd`. An awaitable connection also reserves its
        /// `ev_closed` seat here, before the caller's close can need it, so
        /// no later step allocates. A refusal reserves nothing.
        pub fn adopt(self: *Self, fd: Fd) !usize {
            if (self.next_conn > Completions.last_issued) return error.IdentifierExhausted;
            try self.conns.ensureUnusedCapacity(self.allocator, 1);
            const seat = self.awaitsClose(fd);
            if (seat) try self.ensureRecord();
            const id = self.next_conn;
            self.next_conn += 1;
            if (seat) self.close_seats += 1;
            self.conns.putAssumeCapacity(id, .{ .fd = fd, .close_seat = seat });
            self.armRecv(id, self.conns.getPtr(id).?);
            return id;
        }
    };
}
