//! Dial or listen opposite Swift over the selected TCP profile. The counter distinguishes
//! two calls to the same published actor from two fresh connections.
const std = @import("std");
const glowcap = @import("glowcap");
const driver = glowcap.driver;
const model = glowcap.ocapn.model;

const Counter = struct {
    count: i64 = 0,

    pub fn handle(self: *Counter, turn: *driver.HostTurn, selector: ?[]const u8, args: driver.Args) !driver.Value {
        defer turn.releaseArguments(args);
        if (!std.mem.eql(u8, selector orelse return error.NoSuchMethod, "next")) return error.NoSuchMethod;
        if (try args.len() != 1) return error.BadInvocation;
        const name = try args.string(0);
        const reply = try turn.turn.arena.print("{d}: {s}", .{ self.count + 1, name });
        self.count += 1;
        return .{ .string = reply };
    }
};

pub fn main(init: std.process.Init) !void {
    var args = std.process.Args.Iterator.init(init.minimal.args);
    _ = args.next();
    const symbol = args.next() orelse return error.MissingTransport;
    if (std.mem.eql(u8, symbol, "onion")) {
        const daemon = try @import("fake_tor").Daemon.start(init.gpa, init.io);
        defer daemon.stop();
        var buffer: [128]u8 = undefined;
        var out = std.Io.File.stdout().writer(init.io, &buffer);
        try out.interface.print("{s} {s}\n", .{ daemon.socksText(), daemon.controlText() });
        try out.interface.flush();
        return daemon.spliceDial();
    }
    inline for ([_]model.transport.Known{ .noise_tcp, .clear_tcp, .tcp }) |transport| {
        if (std.mem.eql(u8, symbol, transport.metadata().symbol)) {
            if (args.next()) |uri| return dial(init, transport, uri);
            return listen(init, transport);
        }
    }
    return error.UnknownTransport;
}

fn dial(init: std.process.Init, comptime transport: model.transport.Known, uri: []const u8) !void {
    const locator = try model.uri.parsePeer(init.gpa, uri);
    defer model.freePeerLocator(init.gpa, locator);
    const session = try driver.connect(init.gpa, init.io, .{ .symbols = &.{transport} }, locator, .ephemeral, .{
        .handshake = driver.default_handshake_budget,
        .settle = driver.default_settle_budget,
    });
    defer session.deinit();
    const counter = try session.fetch("counter");
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    for ([_][]const u8{ "café", "🌙" }, [_][]const u8{ "1: café", "2: 🌙" }) |arg, expected| {
        const answer = try session.call(counter, "next", &.{.{ .string = arg }}, arena.allocator());
        if (answer != .fulfilled or answer.fulfilled != .string or
            !std.mem.eql(u8, answer.fulfilled.string, expected)) return error.UnexpectedReply;
    }
}

fn listen(init: std.process.Init, comptime transport: model.transport.Known) !void {
    const io = init.io;
    const server = try driver.listen(init.gpa, io, .{ .symbols = &.{transport} }, transport.metadata().symbol, .{
        .designator = "127.0.0.1:0",
    }, if (transport == .tcp) .ephemeral else .{ .keyed = try driver.drawSessionSecret(io) }, .{
        .handshake = driver.default_handshake_budget,
        .settle = driver.default_settle_budget,
    });
    defer server.deinit();
    try server.publish("counter", Counter, .{});
    const uri = try model.uri.writePeer(init.gpa, try server.advertisedLocator());
    defer init.gpa.free(uri);
    var buffer: [1024]u8 = undefined;
    var out = std.Io.File.stdout().writer(io, &buffer);
    try out.interface.print("{s}\n", .{uri});
    try out.interface.flush();
    if (!try server.waitAcceptable(driver.default_handshake_timeout_ms)) return error.AcceptTimedOut;
    var session = try server.accept();
    defer session.deinit();
    try session.serve();
}
