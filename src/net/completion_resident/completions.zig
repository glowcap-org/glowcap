//! The completion side of `net.completion_resident`: arming receives and
//! sends, turning backend completions into ready records, and keeping the
//! readiness descriptor readable while records wait.

const std = @import("std");
const foundation = @import("foundation");

const completion = @import("../completion/loop.zig");
const failure_projection = @import("../completion/failure_projection.zig");
const resident_mod = @import("../multiplexed_resident.zig");

/// Adapters own the high bits of user_data. Keep the operation in the
/// low bits, as the completion loop does, and the row id immediately above.
pub const Kind = enum(u4) { connect, dial_close, recv, send, close, accept, listen_close, listen_ready, watch };

/// One descriptor whose readiness wakes the park (`watch`). Rows are never
/// removed: a completion names its row by index.
pub const Watch = struct { fd: i32, armed: bool };

pub fn userData(kind: Kind, id: usize) u64 {
    return (@as(u64, id) << 4) | @backingInt(kind);
}

fn kindOf(user_data: u64) Kind {
    return @fromBackingInt(@as(u4, @truncate(user_data)));
}

fn idOf(user_data: u64) usize {
    return @intCast(user_data >> 4);
}

pub const acceptRefusalPersists = failure_projection.acceptRefusalPersists;

pub fn Machine(comptime Self: type) type {
    return struct {
        // Keep the resident's 56-bit namespace unless a deeper stack needs
        // more than four high bits. Local counters also need a stop value.
        const Backend = @FieldType(Self, "backend");
        // Only an adapter or a backend that can be wrapped declares a depth.
        const depth = if (@hasDecl(Backend, "adapter_depth")) Backend.adapter_depth else 0;
        pub const max_id = @min(std.math.maxInt(usize), std.math.maxInt(u60) >> @max(4, depth));
        pub const last_issued = @min(max_id, std.math.maxInt(usize) - 1);

        const Conn = Self.Conn;
        const Listener = Self.Listener;
        const Failures = @import("failures.zig");
        const Fd = Self.Fd;

        /// Keep the first resident-wide failure. `drain_ready` reports it.
        pub fn latch(self: *Self, err: anyerror) void {
            if (self.failure == null) self.failure = err;
        }

        /// Queue the connection's receive for the `beforeWait` that precedes
        /// a park. A verb that frees the receive slot ends with the re-arm
        /// held here, so the submit it needs rides the park's.
        pub fn armRecv(self: *Self, id: usize, conn: *Conn) void {
            if (!conn.receiving() or conn.recv != .idle) return;
            self.recv_queue.append(self.allocator, id) catch {
                // The queue is the only allocation on this path; a refusal
                // arms this receive alone rather than losing it.
                return startRecv(self, id, conn);
            };
            conn.recv = .queued;
        }

        fn startRecv(self: *Self, id: usize, conn: *Conn) void {
            self.backend.submitRecv(userData(.recv, id), conn.fd) catch |err| {
                Failures.readFailed(self, id, conn, err, null);
                record(self, id, resident_mod.ev_readable);
                return;
            };
            conn.recv = .armed;
            conn.inflight += 1;
        }

        pub fn startSend(self: *Self, id: usize, conn: *Conn) void {
            if (conn.send == .armed or conn.close == .closing) return;
            if (conn.front.items.len == conn.sent) {
                if (conn.back.items.len == 0) return;
                std.mem.swap(std.ArrayList(u8), &conn.front, &conn.back);
                retireStaging(self, &conn.back);
                conn.sent = 0;
            }
            self.backend.submitSend(userData(.send, id), conn.fd, conn.front.items[conn.sent..]) catch |err| {
                failSend(self, id, conn, err, null);
                return;
            };
            conn.send = .armed;
            conn.inflight += 1;
        }

        /// Arm the listener's accept. The accepted slot and the record seat the
        /// completion will use are reserved first, so a completion never needs
        /// an allocation. A refusal changes no admission state, though a
        /// reservation may have grown capacity.
        pub fn armAccept(self: *Self, listener: *Listener) !void {
            if (listener.accept_armed) return;
            try listener.accepted.ensureUnusedCapacity(self.allocator, 1);
            try self.ensureRecord();
            try self.backend.submitAccept(userData(.accept, listener.token), listener.fd);
            self.accept_seats += 1;
            listener.accept_armed = true;
        }

        /// Re-arm an admitted listener. A memory refusal is paced debt the
        /// runtime retries (`retryRearms`), and any other refusal fails the
        /// resident as before.
        pub fn rearmOrOwe(self: *Self, listener: *Listener) void {
            if (listener.rearm_owed) return;
            armAccept(self, listener) catch |err| {
                if (err != error.OutOfMemory) return latch(self, err);
                listener.rearm_owed = true;
                self.rearm_owed_count += 1;
            };
        }

        /// Whether any listener awaits a paced re-arm. A latched failure ends
        /// the debt: the runtime takes it at `drain_ready`.
        pub fn owesRearm(ctx: *anyopaque) bool {
            const self: *Self = @ptrCast(@alignCast(ctx));
            return self.rearm_owed_count != 0 and self.failure == null;
        }

        /// Try each owed re-arm once. Success clears the debt, a memory refusal
        /// keeps it, and any other error latches and clears it. It stops at the
        /// first latched failure and never touches connections.
        pub fn retryRearms(ctx: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            var listeners = self.listeners.valueIterator();
            while (listeners.next()) |entry| {
                if (self.failure != null) return;
                const listener = entry.*;
                if (!listener.rearm_owed) continue;
                armAccept(self, listener) catch |err| {
                    if (err == error.OutOfMemory) continue;
                    latch(self, err);
                };
                listener.rearm_owed = false;
                self.rearm_owed_count -= 1;
            }
        }

        /// Turn available completions into held bytes, records, and re-armed
        /// operations. An ordinary pump stops on a short batch. The runtime's `reap` and
        /// `drain_ready` verbs and `beforeWait` run it, and a read verb runs
        /// it first when no receive is held, so bytes that landed since the
        /// last pump answer now. A verb that only arms or stages leaves what
        /// it armed to the reap at the turn's end: each pump walks every
        /// wrapped backend, so one per verb would cost the round trip more
        /// than it finds. It submits nothing: the backend keeps what the verb
        /// armed until `beforeWait`, and a record reaped here waits in
        /// `records`, which `ready_pending` reports.
        pub fn pump(self: *Self) void {
            reap(self, null);
        }

        /// An awaited close can use the remainder of the same peek budget
        /// to refine its scalar write while its read is still outstanding.
        /// Backend readiness can describe unrelated or adapter-internal work.
        pub fn reap(self: *Self, draining: ?*const Conn) void {
            var out: [64]completion.Completion = undefined;
            var turns: usize = 0;
            while (turns < 64) : (turns += 1) {
                const n = self.backend.peek(&out) catch |err| {
                    latch(self, err);
                    break;
                };
                for (out[0..n]) |comp| dispatch(self, comp);
                if (n == out.len) continue;
                const conn = draining orelse break;
                if (conn.recv != .armed or conn.failures.write != .failed or
                    !conn.failures.needsDetail() or !self.backend.readyPending()) break;
            }
        }

        /// The turn is ending: start every send a batch left staged, and
        /// before a park every queued receive, and hand the queue to the
        /// kernel in one submit. What that submit completes inline (a
        /// loopback send finishes inside it) is reaped now, so a completion
        /// that leaves no record does not wake the park. The reap can arm
        /// more (a fed starved receive, a wrapped backend's next step), so
        /// the queue is handed over once more. A submit with nothing queued
        /// costs no syscall. Before the caller runs, the queued receives
        /// stay queued, so a turn that only consumed a reply submits nothing.
        pub fn beforeWait(self: *Self, after: resident_mod.AfterTurn) void {
            // Writes queued during the turn start now and go to the kernel in
            // one submit. A receive re-arm waits until a park. That is safe
            // because nothing can arrive for a re-armed receive until the
            // kernel has the request, and the runtime always calls
            // `beforeWait` before it parks (ADR-0060).
            for (self.send_queue.items) |id| {
                const conn = self.conns.getPtr(id) orelse continue;
                if (conn.send != .queued) continue;
                conn.send = .idle;
                startSend(self, id, conn);
            }
            self.send_queue.clearRetainingCapacity();
            if (after == .park) startQueuedRecvs(self);
            submitQueued(self);
            pump(self);
            if (after == .park) startQueuedRecvs(self);
            submitQueued(self);
        }

        fn startQueuedRecvs(self: *Self) void {
            for (self.recv_queue.items) |id| {
                const conn = self.conns.getPtr(id) orelse continue;
                if (!conn.receiving() or conn.recv != .queued) continue;
                conn.recv = .idle;
                startRecv(self, id, conn);
            }
            self.recv_queue.clearRetainingCapacity();
        }

        /// Park in the backend's own queue until a completion lands, a
        /// watched descriptor reads ready, or `timeout_ms` passes, and turn
        /// what arrived into records. `.woke` also answers a failure, which
        /// `ready_pending` now reports. `beforeWait` ran first, so the turn's
        /// queue is in the kernel.
        /// The watches are armed here, as the park begins: a descriptor
        /// that reads ready now ends the park at once, where a watch armed
        /// earlier would have been reaped by a verb and left the park
        /// asleep beside the wake it announced. A failure already latched, or
        /// one met while arming, ends the park before any wait. A watch the
        /// backend refused before it registered anything (`error.OutOfMemory`
        /// or `error.EpollWatchLimit`) answers `.unavailable` without waiting,
        /// since a park missing a watch could sleep through its wake. The
        /// watches armed before it stay armed until they complete.
        pub fn park(self: *Self, timeout_ms: i32) resident_mod.MultiplexedResident.Park {
            if (self.failure != null) return .woke;
            armWatches(self) catch |err| {
                if (err == error.OutOfMemory or err == error.EpollWatchLimit) return .unavailable;
                latch(self, err);
                return .woke;
            };
            var out: [64]completion.Completion = undefined;
            const n = self.backend.poll(&out, timeout_ms) catch |err| {
                latch(self, err);
                return .woke;
            };
            for (out[0..n]) |comp| dispatch(self, comp);
            if (n == out.len) pump(self);
            return if (n != 0) .woke else .timeout;
        }

        /// Wake the next park when `fd` reads ready, consuming nothing from
        /// it. Each park arms the watch once and its completion disarms it,
        /// so one event posts one completion and a descriptor that stays
        /// readable posts no more until the next park.
        pub fn watch(self: *Self, fd: i32) error{OutOfMemory}!void {
            for (self.watches.items) |row| if (row.fd == fd) return;
            if (self.watches.items.len > max_id) return error.OutOfMemory;
            try self.watches.append(self.allocator, .{ .fd = fd, .armed = false });
        }

        /// Arm each watch not yet armed, in order. A refusal leaves the rows
        /// after the refused one for the next park.
        fn armWatches(self: *Self) !void {
            for (self.watches.items, 0..) |*row, index| {
                if (row.armed) continue;
                try self.backend.submitPoll(userData(.watch, index), row.fd, .readable);
                row.armed = true;
            }
        }

        /// Hand every armed operation to the kernel now. A backend that
        /// submits as it arms makes this free.
        pub fn submitQueued(self: *Self) void {
            self.backend.flush() catch |err| {
                latch(self, err);
            };
        }

        /// Start `conn`'s staged bytes at the next `beforeWait`, so every
        /// batch of the turn leaves in one send. A message-framed connection
        /// starts now: its batch is one packet, and the packet boundary is the
        /// batch boundary.
        pub fn queueSend(self: *Self, id: usize, conn: *Conn) void {
            if (self.backend.wireFraming(conn.fd) == .message) return startSend(self, id, conn);
            if (conn.send != .idle or conn.close != .open) return;
            if (conn.front.items.len == conn.sent and conn.back.items.len == 0) return;
            self.send_queue.append(self.allocator, id) catch {
                // The queue is the only allocation on this path; a refusal
                // sends this batch alone rather than losing it.
                return startSend(self, id, conn);
            };
            conn.send = .queued;
        }

        pub fn dispatch(self: *Self, comp_in: completion.Completion) void {
            var comp = comp_in;
            const id = idOf(comp.user_data);
            const kind = kindOf(comp.user_data);
            // The backend reads ENOBUFS as an empty receive pool, since it
            // cannot tell which operation completed. On any other operation
            // it is the kernel short of socket memory, a failure with a cause.
            if (comp.recv_no_buffer and kind != .recv) {
                comp.recv_no_buffer = false;
                comp.failure = error.SystemResources;
            }
            switch (kind) {
                .connect, .dial_close => {
                    defer recycle(self, comp);
                    const dial = self.dials.getPtr(id) orelse return;
                    dial.inflight -= 1;
                    switch (dial.state) {
                        .connecting => {
                            std.debug.assert(kind == .connect);
                            if (comp.result < 0) {
                                dial.state = .{ .failed = failure_projection.primary(comp, error.ConnectionRefused) };
                                keepDialChain(self, id, comp);
                            } else dial.state = .connected;
                        },
                        .cancelling => |*failure| {
                            if (kind == .dial_close and comp.result < 0) {
                                failure.* = failure_projection.primary(comp, error.CloseFailed);
                                keepDialChain(self, id, comp);
                            }
                        },
                        .connected, .failed => unreachable,
                    }
                    if (dial.inflight == 0) record(self, id, resident_mod.ev_connect);
                },
                .recv => {
                    const conn = self.conns.getPtr(id) orelse {
                        recycle(self, comp);
                        return;
                    };
                    conn.inflight -= 1;
                    if (!conn.receiving()) {
                        if (comp.result < 0 and comp.failure_origin == .terminal_io and comp.borrowed.failureChain() != null) {
                            if (conn.draining() and conn.send == .armed) {
                                conn.recv = .{ .draining_failure = comp };
                                return;
                            }
                            if (conn.failures.write == .failed and (conn.draining() or conn.close_wait != .none))
                                Failures.refineLatch(self, id, conn, comp);
                        }
                        conn.recv = .idle;
                        recycle(self, comp);
                        return retireIfQuiet(self, id, conn);
                    }
                    if (comp.recv_no_buffer) {
                        conn.recv = .starved;
                        self.starved.append(self.allocator, id) catch {
                            Failures.readFailed(self, id, conn, error.SystemResources, null);
                            record(self, id, resident_mod.ev_readable);
                        };
                        return;
                    }
                    if (comp.result > 0) {
                        conn.recv = .{ .holding = .{ .comp = comp, .offset = 0 } };
                    } else {
                        if (comp.result < 0) {
                            const cause = failure_projection.primary(comp, error.ConnectionLost);
                            Failures.readFailed(self, id, conn, cause, comp);
                        } else conn.recv = .eof;
                        recycle(self, comp);
                    }
                    record(self, id, resident_mod.ev_readable);
                },
                .send => {
                    const conn = self.conns.getPtr(id) orelse return recycle(self, comp);
                    conn.inflight -= 1;
                    // Only a marked send can confirm the ignored read's
                    // terminal failure. A successful or independent write
                    // releases the read without reporting it.
                    const held = if (conn.recv == .draining_failure) conn.recv.draining_failure else null;
                    if (conn.close != .closing and comp.result <= 0) {
                        const source = if (comp.failure_origin == .terminal_io) held orelse comp else comp;
                        failSend(self, id, conn, failure_projection.primary(source, error.ConnectionLost), source);
                    }
                    if (held) |read| {
                        conn.recv = .idle;
                        recycle(self, read);
                    }
                    conn.send = .idle;
                    recycle(self, comp);
                    if (conn.close == .closing) return retireIfQuiet(self, id, conn);
                    if (comp.result <= 0) return;
                    // A packet leaves whole or not at all.
                    if (self.backend.wireFraming(conn.fd) == .message and
                        @as(usize, @intCast(comp.result)) != conn.front.items.len - conn.sent)
                    {
                        failSend(self, id, conn, error.WriteFailed, null);
                        return;
                    }
                    conn.sent += @intCast(comp.result);
                    if (conn.sent == conn.front.items.len) {
                        retireStaging(self, &conn.front);
                        conn.sent = 0;
                    }
                    startSend(self, id, conn);
                    if (conn.owes_writable) {
                        conn.owes_writable = false;
                        record(self, id, resident_mod.ev_writable);
                    }
                },
                .close => {
                    const conn = self.conns.getPtr(id) orelse return recycle(self, comp);
                    conn.inflight -= 1;
                    if (conn.close_wait == .awaited) {
                        // The awaiting caller's close answers through the seat
                        // reserved at adoption, whatever the backend reported.
                        std.debug.assert(conn.close_seat);
                        conn.close_seat = false;
                        self.close_seats -= 1;
                        // Only a backend that declares `close_claimable` (the
                        // external provider backend) reports a claimable close.
                        const claimable = @hasDecl(Backend, "close_claimable") and comp.result == Backend.close_claimable;
                        conn.close_wait = if (claimable) .claimable else .none;
                        self.records.pushBackAssumeCapacity(.{ .subject = id, .events = resident_mod.ev_closed });
                    }
                    // A carrier can lend its terminal failure with the close.
                    // The borrow keeps its physical handle live until returned.
                    recycle(self, comp);
                    retireIfQuiet(self, id, conn);
                },
                .listen_close => {
                    self.closing_listeners -= 1;
                    recycle(self, comp);
                },
                .watch => {
                    const row = &self.watches.items[id];
                    row.armed = false;
                    // The runtime owns a watched descriptor for the
                    // resident's whole life, so a watch that fails is a
                    // wake the runtime would never get again.
                    if (comp.result < 0) latch(self, comp.failure orelse error.WatchFailed);
                    recycle(self, comp);
                },
                .listen_ready => {
                    defer recycle(self, comp);
                    self.listen_waits -= 1;
                    // A listener stopped during setup finds no row.
                    const listener = self.listeners.get(id) orelse return;
                    listener.setup = if (comp.result < 0)
                        .{ .failed = failure_projection.primary(comp, error.ListenFailed) }
                    else
                        .ready;
                    record(self, listener.route, resident_mod.ev_listen);
                },
                .accept => {
                    const report = if (comp.borrowed.failureChain()) |chain| chain.* else null;
                    recycle(self, comp);
                    const listener = self.listeners.get(id) orelse {
                        // A stopped listener's canceled accept, or one that
                        // won the race with the stop.
                        if (comp.result >= 0) self.backend.closeFd(acceptedFd(comp));
                        return;
                    };
                    // The arm reserved this completion's seat and slot.
                    std.debug.assert(listener.accept_armed);
                    listener.accept_armed = false;
                    self.accept_seats -= 1;
                    if (comp.result >= 0) {
                        listener.accepted.pushBackAssumeCapacity(acceptedFd(comp));
                        self.records.pushBackAssumeCapacity(.{ .subject = listener.route, .events = resident_mod.ev_accept });
                    } else {
                        const chain = report orelse foundation.FailureChain.init(comp.failure orelse error.AcceptFailed);
                        if (comp.failure_origin == .retired_arrival or acceptRefusalPersists(chain.cause)) {
                            std.debug.assert(listener.accept_failure == null);
                            listener.accept_failure = if (comp.failure_origin == .retired_arrival) .{ .arrival = chain } else .{ .listener = chain };
                            self.records.pushBackAssumeCapacity(.{ .subject = listener.route, .events = resident_mod.ev_accept });
                            return;
                        }
                    }
                    // Past the unclaimed bound the listener waits for a
                    // claim, which re-arms it (`finishAccept`).
                    if (listener.accepted.len < Self.max_unclaimed_accepts)
                        rearmOrOwe(self, listener);
                },
            }
        }

        fn acceptedFd(comp: completion.Completion) Fd {
            return comp.accepted_fd orelse comp.result;
        }

        pub fn retireIfQuiet(self: *Self, id: usize, conn: *Conn) void {
            if (conn.close == .closing and conn.inflight == 0 and conn.close_wait != .claimable)
                releaseConn(self, id, conn);
        }

        fn releaseConn(self: *Self, id: usize, conn: *Conn) void {
            if (conn.close_seat) self.close_seats -= 1;
            retireStaging(self, &conn.front);
            retireStaging(self, &conn.back);
            std.debug.assert(self.conns.remove(id));
            // idempotent: only a failed, unclaimed row kept a chain.
            _ = self.conn_failures.remove(id);
        }

        /// Stop offering these bytes. An adapter can finish its external
        /// send while a physical send still borrows the front. Keep that
        /// allocation until the connection retires. The back was never lent.
        fn failSend(self: *Self, id: usize, conn: *Conn, cause: anyerror, comp: ?completion.Completion) void {
            conn.sent = conn.front.items.len;
            retireStaging(self, &conn.back);
            Failures.writeFailed(self, id, conn, cause, comp);
            record(self, id, resident_mod.ev_write_failed | resident_mod.ev_readable | resident_mod.ev_writable);
        }

        /// Copy the structured failure a backend lent with `comp` before the
        /// borrow returns. The first failure per row wins.
        fn keepDialChain(self: *Self, id: usize, comp: completion.Completion) void {
            const chain = comp.borrowed.failureChain() orelse return;
            const slot = self.dial_failures.getOrPut(self.allocator, id) catch return; // best-effort: the scalar cause remains.
            if (!slot.found_existing) slot.value_ptr.* = chain.*;
        }

        /// Return a drained staging buffer to the spare list, or free it when
        /// the list is full or the buffer outgrew a spare.
        fn retireStaging(self: *Self, staging: *std.ArrayList(u8)) void {
            if (staging.capacity == 0) return;
            if (staging.capacity <= self.options.spare_send_bytes and
                self.spare_sends.items.len < self.spare_sends.capacity)
            {
                staging.clearRetainingCapacity();
                self.spare_sends.appendAssumeCapacity(staging.*);
            } else staging.deinit(self.allocator);
            staging.* = .empty;
        }

        /// Return a completion's pool buffer, if it holds one, and hand the
        /// freed buffer to a starved receive.
        pub fn recycle(self: *Self, comp: completion.Completion) void {
            if (!comp.borrowed.active()) return;
            self.backend.recycleBorrowed(comp);
            feedStarved(self);
        }

        fn feedStarved(self: *Self) void {
            while (self.starved.pop()) |id| {
                const conn = self.conns.getPtr(id) orelse continue;
                if (conn.recv != .starved) continue;
                conn.recv = .idle;
                armRecv(self, id, conn);
                return;
            }
        }

        pub fn forgetStarved(self: *Self, id: usize) void {
            for (self.starved.items, 0..) |queued, index| if (queued == id) {
                std.debug.assert(self.starved.swapRemove(index) == id);
                return;
            };
        }

        /// Keeps the capacity law: armed accepts and awaitable closes hold their seats.
        fn record(self: *Self, subject: usize, events: u32) void {
            self.ensureRecord() catch {
                return latch(self, error.OutOfMemory);
            };
            self.records.pushBackAssumeCapacity(.{ .subject = subject, .events = events });
        }
    };
}
