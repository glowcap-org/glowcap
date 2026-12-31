//! TCP close after a terminal message: the peer gets bytes and EOF,
//! while the resident drains unread input and waits for the peer's EOF.
//! The runtime owns the deadline. Its explicit abort must end that wait.
const std = @import("std");
const builtin = @import("builtin");
const glowcap = @import("glowcap");
const harness = @import("completion_resident/harness.zig");

const net = glowcap.net;
const model = glowcap.ocapn.model;
const mux = net.multiplexed_resident;

comptime {
    _ = Tests(net.Backend);
    if (builtin.target.os.tag == .linux) _ = Tests(net.epoll_white_box.TestBackend);
}

fn Tests(comptime Backend: type) type {
    return struct {
        const H = harness.Harness(Backend);
        const Resident = H.Resident;
        const Events = H.Events;
        const Case = enum { unread, armed, deadline };

        test "after-abort TCP close delivers terminal bytes then EOF with unread input" {
            try exercise(.unread);
        }

        test "after-abort TCP close keeps an armed receive until the partner ends its stream" {
            try exercise(.armed);
        }

        test "a deadline abort overrides after-abort TCP close while the partner stays open" {
            try exercise(.deadline);
        }

        fn exercise(which: Case) !void {
            if (!(builtin.target.os.tag == .linux or builtin.target.os.tag.isDarwin())) return error.SkipZigTest;
            const allocator = std.testing.allocator;
            var server = try H.open();
            defer H.retire(&server);
            var client = try H.open();
            defer H.retire(&client);
            var server_events = Events{ .resident = server.resident() };
            defer server_events.deinit();
            var client_events = Events{ .resident = client.resident() };
            defer client_events.deinit();
            const pair = try H.connectPair(allocator, &server, &client, &server_events, &client_events);
            defer model.freePeerLocator(allocator, pair.locator);
            const accepting = server.resident();
            const dialing = client.resident();

            if (which == .unread) {
                // More than the backend's 4096-byte receive: one completed
                // receive stays unread, with further bytes in the TCP stream.
                var input: [8192]u8 = undefined;
                H.fill(&input, 0);
                try std.testing.expectEqual(@as(isize, input.len), dialing.tryWrite(pair.client_conn, &input));
                dialing.flushWrites(pair.client_conn);
                try flushSent(&client, pair.client_conn, &server);
                try server_events.await(pair.server_conn, mux.ev_readable);
                try std.testing.expect(server.conns.getPtr(pair.server_conn).?.recv == .holding);
            } else {
                accepting.beforeWait(.park);
                try std.testing.expect(server.conns.getPtr(pair.server_conn).?.recv == .armed);
            }

            const terminal = "the session ended for memory";
            try std.testing.expectEqual(@as(isize, terminal.len), accepting.tryWrite(pair.server_conn, terminal));
            accepting.flushWrites(pair.server_conn);
            // The peer has not ended its stream. Neither a buffered receive
            // nor a receive already submitted can turn this into a full close.
            try std.testing.expect(accepting.connCloseOutcome(pair.server_conn, .after_abort) == .pending);
            // The kernel may finish the send in a later turn. Its wake
            // must advance close before the client can see EOF.
            // In the unread case, release the session before the next poll.
            const mode: mux.CloseMode = if (which == .unread) .no_wait else .after_abort;
            if (server.conns.getPtr(pair.server_conn).?.draining()) {
                try server_events.await(pair.server_conn, mux.ev_writable);
                try std.testing.expect(accepting.connCloseOutcome(pair.server_conn, mode) == .pending);
            }
            try readTerminal(&client, pair.client_conn, &client_events, &server_events, terminal);
            // Physical EOF at the peer proves write shutdown happened. Its
            // still-open write half must continue to hold the closing resident.
            try std.testing.expect(accepting.connCloseOutcome(pair.server_conn, mode) == .pending);

            if (which == .armed) {
                // EOF closed only the server's writes. Its receive that was
                // already armed must still consume later partner input.
                const late = "input after terminal EOF";
                try std.testing.expectEqual(@as(isize, late.len), dialing.tryWrite(pair.client_conn, late));
                dialing.flushWrites(pair.client_conn);
                try flushSent(&client, pair.client_conn, &server);
                try server_events.await(pair.server_conn, mux.ev_readable);
                try std.testing.expect(accepting.connCloseOutcome(pair.server_conn, .after_abort) == .pending);
            }

            if (which == .deadline) {
                // No sleep guesses when the runtime's deadline should fire.
                // Invoke exactly the override it uses when that deadline expires.
                const outcome = accepting.connAbortOutcome(pair.server_conn, .awaited) orelse return error.MissingAbort;
                switch (outcome) {
                    .complete => {},
                    .pending => return error.DeadlineStillWaitsForPartner,
                    .failed => |failure| return failure.chain.cause,
                }
                try std.testing.expect(accepting.connCloseOutcome(pair.server_conn, .after_abort) == .complete);
            } else {
                try finishClose(dialing, pair.client_conn, .awaited, &client_events, &server_events);
                try finishClose(accepting, pair.server_conn, mode, &server_events, &client_events);
            }
        }

        /// Wait for the sender's staging to reach the kernel, without reading
        /// any of the receiver's input or assuming a loopback delivery latency.
        fn flushSent(sender: *Resident, id: usize, receiver: *Resident) !void {
            const deadline = net.clock.nowMonotonicMs() + H.wait_budget_ms;
            while (true) {
                sender.resident().beforeWait(.park);
                receiver.resident().beforeWait(.park);
                const conn = sender.conns.getPtr(id).?;
                if (conn.send == .idle and conn.front.items.len == conn.sent and conn.back.items.len == 0) return;
                if (net.clock.nowMonotonicMs() >= deadline) return error.InputNeverSent;
                _ = try H.park(sender.resident(), 10);
            }
        }

        fn readTerminal(reader: *Resident, id: usize, events: *Events, partner: *Events, expected: []const u8) !void {
            var bytes: [64]u8 = undefined;
            var offset: usize = 0;
            const deadline = net.clock.nowMonotonicMs() + H.wait_budget_ms;
            while (true) {
                if (net.clock.nowMonotonicMs() >= deadline) return error.TerminalEofNeverArrived;
                const count = reader.resident().tryRead(id, &bytes);
                if (count == mux.would_block) {
                    _ = try events.awaitOrPartner(partner, id, mux.ev_readable | mux.ev_closed);
                    continue;
                }
                // A reset instead of EOF loses this witness, even if the
                // terminal bytes arrived before the reset did.
                try std.testing.expect(count >= 0);
                if (count == 0) break;
                const n: usize = @intCast(count);
                try std.testing.expect(offset + n <= expected.len);
                try std.testing.expectEqualSlices(u8, expected[offset..][0..n], bytes[0..n]);
                offset += n;
            }
            try std.testing.expectEqual(expected.len, offset);
        }

        fn finishClose(ops: net.MultiplexedResident, id: usize, mode: mux.CloseMode, events: *Events, partner: *Events) !void {
            const deadline = net.clock.nowMonotonicMs() + H.wait_budget_ms;
            while (true) {
                if (net.clock.nowMonotonicMs() >= deadline) return error.CloseNeverCompleted;
                switch (ops.connCloseOutcome(id, mode)) {
                    .complete => return,
                    .failed => |failure| return failure.chain.cause,
                    .pending => _ = try events.awaitOrPartner(partner, id, mux.ev_closed | mux.ev_readable | mux.ev_writable),
                }
            }
        }
    };
}
