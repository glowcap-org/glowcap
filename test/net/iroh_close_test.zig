//! Closing a blocking iroh connection: `closeGracefully` joins the library's
//! release and reports a partner that did not acknowledge the last bytes.

const std = @import("std");
const engine = @import("engine");
const net = @import("net");
const iroh = @import("iroh");
const stub = @import("iroh_sidecar_stub.zig");
const script = @import("iroh_script_platform.zig");

const Fixture = struct {
    threaded: std.Io.Threaded,
    transport: iroh.Resident,
    peer: engine.Peer,
    read: [8]u8,
    write: [8]u8,
    connection: net.Connection,

    fn init(self: *Fixture) !void {
        script.reset();
        stub.next_connect = @ptrFromInt(2);
        self.threaded = .init(std.testing.allocator, .{});
        errdefer self.threaded.deinit();
        self.transport = script.resident(self.threaded.io());
        self.peer = .init(std.testing.allocator);
        errdefer self.peer.deinit();
        self.connection = try self.transport.netlayer().dial(
            &self.peer,
            iroh.locator("0000000000000000000000000000000000000000000000000000000000000000"),
            .{ .read = &self.read, .write = &self.write },
            .inherit,
        );
    }

    fn deinit(self: *Fixture) void {
        self.connection.deinit();
        self.peer.deinit();
        self.threaded.deinit();
    }
};

test "a graceful close reports a partner that did not acknowledge" {
    var fixture: Fixture = undefined;
    try fixture.init();
    stub.conn_free_fails = true;
    const failure = fixture.connection.closeGracefully(100);
    const later = fixture.connection.takeFailure();
    fixture.deinit();
    try std.testing.expectEqual(@as(usize, 1), stub.conn_free_count);
    try std.testing.expectEqual(error.WriteFailed, (failure orelse return error.CloseFailureLost).cause);
    try std.testing.expect(later == null);
}

test "a graceful close releases the connection once and ends both directions" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try std.testing.expect(fixture.connection.closeGracefully(100) == null);
    try std.testing.expect(fixture.connection.closeGracefully(100) == null);
    try std.testing.expectEqual(@as(usize, 1), stub.conn_free_count);
    try std.testing.expectError(error.EndOfStream, fixture.connection.r.takeByte());
    try std.testing.expectError(error.WriteFailed, fixture.connection.w.writeAll("more than the buffer"));
}

test "destroying an unclosed connection releases it once" {
    var fixture: Fixture = undefined;
    try fixture.init();
    stub.conn_free_fails = true;
    fixture.deinit();
    try std.testing.expectEqual(@as(usize, 1), stub.conn_free_count);
}
