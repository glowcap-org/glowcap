//! `net.completion_resident` listeners over the platform TCP backend: an
//! accept the kernel refused for descriptor quota reaches the claim as a
//! failure and does not re-arm, only an arrival's own failure re-arms, and a
//! listener stops accepting at the unclaimed bound and resumes on a claim.

const std = @import("std");
const builtin = @import("builtin");
const glowcap = @import("glowcap");
const harness = @import("completion_resident/harness.zig");
const FailingOnce = @import("../support/failing_once.zig").FailingOnce;

const net = glowcap.net;
const model = glowcap.ocapn.model;
const er = net.multiplexed_resident;

// Exercise readiness-driven sends on Linux even when io_uring is available.
comptime {
    _ = Tests(net.Backend);
    if (builtin.target.os.tag == .linux) _ = Tests(net.epoll_white_box.TestBackend);
}

fn Tests(comptime Backend: type) type {
    return struct {
        const H = harness.Harness(Backend);
        const Resident = H.Resident;
        const Events = H.Events;
        const open = H.open;
        const retire = H.retire;
        const connectPair = H.connectPair;
        const fill = H.fill;
        const park = H.park;
        const listenRow = H.listenRow;
        const localLocator = H.localLocator;
        const arrival = H.arrival;
        const expectCapacityLaw = H.expectCapacityLaw;
        const refuse_first = H.refuse_first;

        test "completion identity: a live dial keeps its request until claimed" {
            var server = try open();
            defer retire(&server);
            var client = try open();
            defer retire(&client);
            const listener = try listenRow(&server, 3);
            const locator = try localLocator(&server, listener);
            defer model.freePeerLocator(server.allocator, locator);
            const ops = client.resident().vtable.dial.?;
            const request = @min(std.math.maxInt(usize), std.math.maxInt(u56));
            if (comptime @bitSizeOf(usize) > 56) {
                const large = ops.start_connect(&client, request + 1, locator, .{}, .application);
                try std.testing.expect(large == .failed and large.failed.classification == error.InvalidOptions);
            }
            try arrival(&server, &client, listener, locator, request);
            const fd = client.dials.get(request).?.fd;
            const duplicate = ops.start_connect(&client, request, locator, .{}, .application);
            try std.testing.expect(duplicate == .failed and duplicate.failed.classification == error.InvalidOptions);
            try std.testing.expectEqual(fd, client.dials.get(request).?.fd);
            var events: Events = .{ .resident = client.resident() };
            defer events.deinit();
            try events.await(request, er.ev_connect);
            try std.testing.expect(ops.finish_connect(&client, request) == .connected);
        }

        test "an accept refusal persists unless the arrival itself failed" {
            const persists = net.completion_resident.acceptRefusalPersists;
            // A reset before a socket is claimed leaves the next arrival available.
            try std.testing.expect(!persists(error.ConnectionAborted));
            // A name alone cannot establish that the backend retired an arrival.
            try std.testing.expect(persists(error.SocketConfigurationFailed));
            // Pressure, a dead listener, and anything unclassified would
            // complete again for as long as the arrival waits.
            try std.testing.expect(persists(error.ProcessFdQuotaExceeded));
            try std.testing.expect(persists(error.SystemFdQuotaExceeded));
            try std.testing.expect(persists(error.OutOfMemory));
            try std.testing.expect(persists(error.InvalidFileDescriptor));
            try std.testing.expect(persists(error.AcceptFailed));
        }

        test "an initial listen refused at any allocation leaves no seat, debt, or leak" {
            var fail_index: usize = 0;
            while (true) : (fail_index += 1) {
                var server = try open();
                defer retire(&server);
                const allocator = server.allocator;
                var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = fail_index });
                server.allocator = failing.allocator();
                const outcome = server.resident().vtable.listen.?.listen(&server, 19, model.transport.tcp, .{ .designator = "127.0.0.1:0" });
                server.allocator = allocator;
                switch (outcome) {
                    .failed => |failure| {
                        try std.testing.expect(failing.has_induced_failure);
                        try std.testing.expectEqual(error.OutOfMemory, failure.cause);
                        try std.testing.expectEqual(@as(usize, 0), server.listeners.count());
                        try std.testing.expectEqual(@as(usize, 0), server.accept_seats);
                        try std.testing.expectEqual(@as(usize, 0), server.rearm_owed_count);
                    },
                    .admitted => |admitted| {
                        try std.testing.expect(!failing.has_induced_failure);
                        const row: *Resident.Listener = @ptrCast(@alignCast(admitted.ready));
                        try std.testing.expect(row.accept_armed);
                        try std.testing.expectEqual(@as(usize, 1), server.accept_seats);
                        try expectCapacityLaw(&server);
                        break;
                    },
                }
            }
        }

        test "a submit refusal after the reservations leaves no seat or listener" {
            if (comptime !@hasDecl(net.epoll_white_box, "TestBackend") or Backend != net.epoll_white_box.TestBackend) return;
            var server = try open();
            defer retire(&server);
            net.epoll_white_box.failNextControl(&server.backend, .INVAL);
            switch (server.resident().vtable.listen.?.listen(&server, 20, model.transport.tcp, .{ .designator = "127.0.0.1:0" })) {
                .failed => |failure| try std.testing.expectEqual(error.EpollControlFailed, failure.cause),
                .admitted => return error.SubmitRefusalLost,
            }
            try std.testing.expectEqual(@as(usize, 0), server.listeners.count());
            try std.testing.expectEqual(@as(usize, 0), server.accept_seats);
            try std.testing.expectEqual(@as(?anyerror, null), server.failure);
        }

        test "a listener stops accepting at the unclaimed bound and resumes on a claim" {
            // A flood of connections costs the listener a bounded number of accepted
            // sockets the runtime has not claimed. Past the bound the resident leaves
            // arrivals in the kernel's listen backlog, and one claim re-arms it.
            const allocator = std.testing.allocator;
            var server = try open();
            defer retire(&server);
            var client = try open();
            defer retire(&client);
            var server_events: Events = .{ .resident = server.resident() };
            defer server_events.deinit();
            var client_events: Events = .{ .resident = client.resident() };
            defer client_events.deinit();
            const server_ops = server.resident().vtable;
            const client_ops = client.resident().vtable;

            const route = 9;
            const listener = switch (server_ops.listen.?.listen(&server, route, model.transport.tcp, .{ .designator = "127.0.0.1:0" })) {
                .admitted => |admitted| admitted.ready,
                .failed => |failure| return failure.cause,
            };
            const locator = switch (server_ops.listen.?.local_locator(&server, listener, model.transport.tcp, allocator)) {
                .locator => |locator| locator,
                .failed => |failure| return failure.cause,
            };
            defer model.freePeerLocator(allocator, locator);

            const bound = Resident.max_unclaimed_accepts;
            const arrivals = bound + 4;
            for (0..arrivals) |i| {
                try std.testing.expect(client_ops.dial.?.start_connect(&client, 100 + i, locator, .{}, .application) == .admitted);
            }
            for (0..arrivals) |i| {
                try client_events.await(100 + i, er.ev_connect);
                switch (client_ops.dial.?.finish_connect(&client, 100 + i)) {
                    .connected => {},
                    .failed => |failure| return failure.chain.cause,
                }
            }
            for (0..bound) |_| try server_events.await(route, er.ev_accept);

            // Every later arrival stays in the kernel: a few more parks accept
            // nothing more, and the listener is not armed.
            const row: *Resident.Listener = @ptrCast(@alignCast(listener));
            for (0..3) |_| _ = try park(server.resident(), 20);
            try std.testing.expect(!try server_events.take(route, er.ev_accept));
            try std.testing.expectEqual(bound, row.accepted.len);
            try std.testing.expect(!row.accept_armed);

            // One claim makes room and the next arrival is accepted.
            switch (server_ops.listen.?.finish_accept(&server, listener)) {
                .connection => |id| try std.testing.expect(id != null),
                .arrival_failed, .failed => |failure| return failure.chain.cause,
            }
            // A readiness backend may accept the next arrival inside finish_accept.
            try std.testing.expect(row.accept_armed or row.accepted.len == bound);
            try server_events.await(route, er.ev_accept);
            try std.testing.expectEqual(bound, row.accepted.len);
        }
    };
}
