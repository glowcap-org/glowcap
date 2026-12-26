//! Ordered WebRTC readiness harvest and completion publication.

const std = @import("std");
const net = @import("net");
const sidecar = @import("../sidecar.zig");

const completion = net.completion;
const ReadyEvent = sidecar.ReadyEvent;
const ev = sidecar.ev;

/// A descriptor outside this backend that one `submitPoll` waits on. The
/// next park that finds it ready completes it once and drops the row.
pub const Watched = struct { user_data: u64, fd: i32, events: i16 };

pub fn Machine(comptime Self: type, comptime Signaling: type, comptime Connections: type) type {
    return struct {
        /// One descriptor that reads ready whenever `poll` has work.
        pub fn readinessFd(self: *const Self) i32 {
            return self.ready_set.descriptor();
        }

        /// Every operation reaches the sidecar or the inbox when submitted.
        pub fn flush(_: *Self) !void {}

        /// Whether a completion is held for the next `peek`. The readiness
        /// descriptor reports work to harvest, not what a harvest already
        /// queued.
        pub fn readyPending(self: *const Self) bool {
            return self.ready.len() != 0;
        }

        /// The wait that still turns in time for the first establishment
        /// deadline. The clock is read only while an answerer is waiting.
        pub fn waitBoundMs(self: *const Self, requested_ms: i32) i32 {
            const due_ms = Signaling.nextAdoptDueMs(self) orelse return requested_ms;
            const left: i32 = @intCast(std.math.clamp(due_ms - net.clock.nowMonotonicMs(), 0, std.math.maxInt(i32)));
            return if (requested_ms < 0) left else @min(requested_ms, left);
        }

        fn dispatchReady(self: *Self, record: ReadyEvent) void {
            const fd = self.by_id.get(record.subject) orelse return;
            if (self.pending_dials.getPtr(fd)) |row| {
                if (record.events & ev.candidate != 0) Signaling.pumpLocalCandidates(self, fd, &row.peer) catch |err| return Signaling.failDial(self, fd, err);
                if (record.events & ev.closed != 0) return Signaling.failDial(self, fd, channelTerminalCause(&row.peer));
                if (record.events & ev.open != 0) return Signaling.finishDial(self, fd);
                return;
            }
            if (self.adopting.getPtr(fd)) |row| {
                if (record.events & ev.candidate != 0) Signaling.pumpLocalCandidates(self, fd, &row.peer) catch |err| return Signaling.failAdopt(self, fd, err);
                if (record.events & ev.closed != 0) {
                    return Signaling.failAdopt(self, fd, channelTerminalCause(&row.peer));
                }
                if (record.events & ev.open != 0) return Signaling.openAdopted(self, fd);
                return;
            }
            const entry = self.conns.getPtr(fd) orelse return;
            if (record.events & ev.candidate != 0) Signaling.pumpLocalCandidates(self, fd, &entry.peer) catch |err| {
                Connections.failOpenConnection(self, entry, err);
                return;
            };
            if (record.events & (ev.readable | ev.closed) != 0) {
                entry.pending.readable_hint = true;
                if (entry.pending.read_ud != null) Connections.completeRecv(self, entry);
            }
            // A closed channel settles a parked write as readily as a parked
            // read: the try-write reports the close, and the shared machine
            // latches it, exactly as the iroh backend handles its own edge.
            if (record.events & (ev.writable | ev.closed) != 0) {
                if (entry.pending.write_ud != null) Connections.completeSend(self, entry);
            }
        }

        fn channelTerminalCause(peer: *const sidecar.Peer) anyerror {
            peer.checkOpen() catch |err| return switch (err) {
                error.Closed => error.WebRtcChannelClosed,
                error.Failed => error.WebRtcChannelFailed,
                error.WouldBlock => error.WebRtcChannelFailed,
            };
            return error.WebRtcChannelFailed;
        }

        /// Non-blocking harvest: drain the signaling wake and apply the thread-safe
        /// queue first (so a row registered this round can claim the events drained
        /// this round), then drain resident readiness records, then fail each
        /// answerer still short of open at its deadline.
        fn harvestReadiness(self: *Self) !bool {
            try self.signal_wake_failure.check();
            var pfds = [_]std.posix.pollfd{
                .{ .fd = self.signal_wake.read, .events = std.posix.POLL.IN, .revents = 0 },
                .{ .fd = self.readiness_fd, .events = std.posix.POLL.IN, .revents = 0 },
            };
            _ = net.poll.wait(&pfds, 0) catch |err| return err;
            var woke = false;
            if (pfds[0].revents & (std.posix.POLL.IN | std.posix.POLL.ERR | std.posix.POLL.HUP) != 0) {
                self.signal_wake.drain() catch |err| {
                    self.signal_wake_failure.record(err);
                    return err;
                };
                woke = true;
            }
            try Signaling.drainSignalIn(
                self,
            );

            if (pfds[1].revents & (std.posix.POLL.IN | std.posix.POLL.ERR | std.posix.POLL.HUP) != 0) {
                var events_buf: [256]ReadyEvent = undefined;
                // One readiness record can complete both a pending read and write;
                // reserve before consuming any record.
                try self.ready.ensureUnusedCapacity(self.allocator, events_buf.len * 2);
                while (true) {
                    const n = try self.resident.drainReady(&events_buf);
                    if (n == 0) break;
                    for (events_buf[0..n]) |record| dispatchReady(self, record);
                    if (n < events_buf.len) break;
                    try self.ready.ensureUnusedCapacity(self.allocator, events_buf.len * 2);
                }
            }
            try Signaling.expireAdopts(self);
            return woke;
        }

        /// Complete once when `fd`, a descriptor this backend does not own,
        /// reads ready for `interest`, has failed, or has hung up. The wait
        /// rides the park's own `poll`, whose set is reserved here so a park
        /// allocates nothing.
        pub fn submitPoll(self: *Self, user_data: u64, fd: i32, interest: completion.Interest) !void {
            try self.park_fds.ensureTotalCapacity(self.allocator, self.watched.items.len + 2);
            try self.watched.append(self.allocator, .{
                .user_data = user_data,
                .fd = fd,
                .events = switch (interest) {
                    .readable, .listener => std.posix.POLL.IN,
                    .writable => std.posix.POLL.OUT,
                },
            });
        }

        /// Retire a pending `submitPoll`, or cancel a connection's receive.
        pub fn submitCancel(self: *Self, cancel_user_data: u64, target_user_data: u64, fd: i32) !void {
            for (self.watched.items, 0..) |row, index| {
                if (row.user_data != target_user_data) continue;
                try self.ready.ensureUnusedCapacity(self.allocator, 2);
                const retired = self.watched.swapRemove(index);
                self.ready.appendAssumeCapacity(.{ .user_data = retired.user_data, .result = -1 });
                self.ready.appendAssumeCapacity(.{ .user_data = cancel_user_data, .result = 0 });
                return;
            }
            return Connections.submitCancel(self, cancel_user_data, target_user_data, fd);
        }

        /// Complete every watch whose descriptor the park found ready.
        /// `fds[i]` is `watched[i]`, and the walk runs backward so a swap
        /// moves only rows it has already read.
        fn completeWatches(self: *Self, fds: []const std.posix.pollfd) !void {
            try self.ready.ensureUnusedCapacity(self.allocator, fds.len);
            var index = fds.len;
            while (index > 0) {
                index -= 1;
                if (fds[index].revents == 0) continue;
                const fired = self.watched.swapRemove(index);
                self.ready.appendAssumeCapacity(.{ .user_data = fired.user_data, .result = 0 });
            }
        }

        /// No submission queue here, so a peek is a zero-timeout poll.
        pub fn peek(self: *Self, out: []completion.Completion) !usize {
            return self.poll(out, 0);
        }

        pub fn poll(self: *Self, out: []completion.Completion, timeout_ms: i32) !usize {
            const pre_wake = try harvestReadiness(self);
            {
                const n = self.ready.drain(out);
                if (n > 0) return n;
            }
            // The wake may have carried only loop-external state (stop) or
            // signaling work that did not complete a connection yet. Either way,
            // the owner loop must get a turn before this backend blocks again.
            if (pre_wake) return 0;

            // The park set is this backend's readiness, then each watch.
            // `submitPoll` reserved its room.
            self.park_fds.clearRetainingCapacity();
            self.park_fds.appendAssumeCapacity(.{ .fd = self.ready_set.descriptor(), .events = std.posix.POLL.IN, .revents = 0 });
            for (self.watched.items) |row| {
                self.park_fds.appendAssumeCapacity(.{ .fd = row.fd, .events = row.events, .revents = 0 });
            }
            _ = net.poll.wait(self.park_fds.items, waitBoundMs(self, timeout_ms)) catch |err| return err;
            try completeWatches(self, self.park_fds.items[1..]);

            _ = try harvestReadiness(self);
            return self.ready.drain(out);
        }
    };
}
