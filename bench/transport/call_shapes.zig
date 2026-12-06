//! The calls `bench-transports` makes and the actor that answers them: the
//! shapes `bench/capnp/echo.capnp` declares for the comparison harnesses, the
//! payloads they carry, and how the client checks a reply.

const std = @import("std");
const glowcap = @import("glowcap");

const driver = glowcap.driver;

const greeting = "hello over the wire";

/// The call shapes. `greet` and `report` are the two `bench/capnp/echo.capnp`
/// declares for the comparison harnesses. `greet` is the smallest message that
/// is still a call. `report` is one application batch: a source name, eight
/// tags, sixty-four integer readings, and a timestamp, answered with a count
/// and a sum the server computes by reading every reading. `blob` is a call
/// with no arguments whose reply is one `blob_bytes` byte string, the cost of
/// a large reply settling a far vow. Its frame outgrows the default
/// `--frame-cap`, so it runs only when `--row=blob` names it, with a cap
/// large enough.
pub const Call = enum { greet, report, blob };

pub const blob_bytes = 16 * 1024;
var blob_payload: [blob_bytes]u8 = undefined;

const report_source = "sensor-17/humidity";
const report_tags = [_]driver.Value{
    .{ .string = "site:lab-3" },   .{ .string = "rack:b2" },
    .{ .string = "unit:percent" }, .{ .string = "model:sht45" },
    .{ .string = "fw:2.4.1" },     .{ .string = "owner:facilities" },
    .{ .string = "tier:gold" },    .{ .string = "region:us-west" },
};
var report_samples: []const i64 = &.{};
var report_args = [_]driver.Value{
    .{ .string = report_source },
    .{ .list = &report_tags },
    .{ .integers = &.{} },
    .{ .integer = 1_760_400_000 },
};
var report_sum: i64 = 0;
pub const max_readings = 16_384;

/// The published actor: `greet` answers a static greeting so the timed loop
/// measures the transport and the protocol turn alone, and `report` sums the
/// readings it was sent, the same work the comparison servers do.
pub const Greeter = struct {
    pub fn handle(_: *Greeter, ht: *driver.HostTurn, selector: ?[]const u8, args: driver.Args) !driver.Value {
        defer ht.releaseArguments(args);
        const verb = selector orelse return error.NoSuchMethod;
        if (std.mem.eql(u8, verb, "greet")) return .{ .string = greeting };
        if (std.mem.eql(u8, verb, "report")) return reportReply(ht, args);
        if (std.mem.eql(u8, verb, "blob")) return .{ .bytes = &blob_payload };
        return error.NoSuchMethod;
    }
};

/// `report(source, tags, samples, at)` answers `{count, sum}` over `samples`.
/// The samples are read where the frame holds them (a word run on the
/// Cap'n Proto codec), and the reply lives in the turn arena, which outlives
/// the borrowed reply.
fn reportReply(ht: *driver.HostTurn, args: driver.Args) !driver.Value {
    if ((try args.len()) != 4) return error.BadArguments;
    const samples = try args.integers(2);
    const count = samples.len;
    var sum: i64 = 0;
    for (samples) |sample| {
        sum = std.math.add(i64, sum, sample) catch return error.BadArguments;
    }
    const entries = try ht.turn.arena.alloc(driver.Value.StructEntry, 2);
    entries[0] = .{ .key = "count", .value = .{ .integer = @intCast(count) } };
    entries[1] = .{ .key = "sum", .value = .{ .integer = sum } };
    return .{ .@"struct" = entries };
}

/// What the client reads from a reply: the greeting, or the report's count
/// and sum. A missing or mistyped field reads as its zero value, which
/// `expected` refuses.
pub const Read = struct { text: []const u8 = "", count: i64 = 0, sum: i64 = 0 };

pub fn readReply(call: Call, reply: driver.Value) Read {
    switch (call) {
        .greet => return .{ .text = if (reply == .string) reply.string else "" },
        .blob => return .{ .text = if (reply == .bytes) reply.bytes else "" },
        .report => {
            var read: Read = .{};
            if (reply != .@"struct") return read;
            for (reply.@"struct") |entry| {
                if (entry.value != .integer) continue;
                if (std.mem.eql(u8, entry.key, "count")) read.count = entry.value.integer;
                if (std.mem.eql(u8, entry.key, "sum")) read.sum = entry.value.integer;
            }
            return read;
        },
    }
}

pub fn expected(call: Call, read: Read) bool {
    return switch (call) {
        .greet => std.mem.eql(u8, read.text, greeting),
        .blob => read.text.len == blob_bytes and std.mem.eql(u8, read.text[0..8], blob_payload[0..8]) and
            std.mem.eql(u8, read.text[blob_bytes - 8 ..], blob_payload[blob_bytes - 8 ..]),
        .report => read.count == report_samples.len and read.sum == report_sum,
    };
}

/// One call of the named shape, returning the fulfilled value. A broken
/// reply is a void value, which `expected` refuses.
pub fn callOnce(session: *driver.Session, greeter: driver.Capability, call: Call, arena: std.mem.Allocator) !driver.Value {
    const outcome = switch (call) {
        .greet => try session.call(greeter, "greet", &.{.{ .string = "world" }}, arena),
        .report => try session.call(greeter, "report", &report_args, arena),
        .blob => try session.call(greeter, "blob", &.{}, arena),
    };
    return switch (outcome) {
        .fulfilled => |value| value,
        .broken => .void,
    };
}

/// Fill the blob's bytes and make `values` the report's readings. `values`
/// must outlive every call.
pub fn prepare(values: []i64) void {
    for (&blob_payload, 0..) |*byte, i| byte.* = @truncate(i *% 31 +% 7);
    report_sum = 0;
    for (values, 0..) |*value, i| {
        value.* = @intCast(100_000 + (i * 7919) % 900_000);
        report_sum += value.*;
    }
    report_samples = values;
    report_args[2] = .{ .integers = values };
}

/// The readings each `report` call carries.
pub fn readings() usize {
    return report_samples.len;
}
