//! Pure framing for carrying one message over a byte stream.
//!
//! Byte-stream netlayers wrap each bare codec frame in a canonical Syrup byte
//! string: decimal body length, `:`, then exactly that many body bytes. This
//! module owns only that syntax, and the one question a spill asks of it: what
//! bytes of a chunk complete the frame waiting. It imports no codec, session,
//! engine, or I/O.

const std = @import("std");
const decimal = @import("decimal.zig");
const Spill = @import("spill.zig").Spill;

/// Room for the widest decimal length and its `:`.
pub const prefix_buffer_bytes: usize = decimal.max_width + 1;

pub const Prefix = union(enum) {
    decoded: struct {
        body: []const u8,
        consumed: usize,
    },
    incomplete,
    malformed,
    too_large,
};

/// Resume a length prefix across slices. `used` includes the colon or
/// the first rejected byte, so the spill never takes bytes from the body
/// or the following frame while looking for the end of the prefix.
const PrefixReader = struct {
    used: usize = 0,
    length: usize = 0,

    const Status = enum { prefix, malformed, too_large, colon };

    inline fn scan(self: *PrefixReader, bytes: []const u8, max_body_bytes: usize) Status {
        for (bytes) |byte| {
            const first = self.used == 0;
            self.used += 1;
            if (byte == ':') return if (first) .malformed else .colon;
            if (byte < '0' or byte > '9') return .malformed;
            if (!first and self.length == 0) return .malformed;
            const digit: usize = byte - '0';
            if (self.length > max_body_bytes / 10 or
                (self.length == max_body_bytes / 10 and digit > max_body_bytes % 10)) return .too_large;
            self.length = self.length * 10 + digit;
        }
        return .prefix;
    }
};

/// Parse one canonical Syrup byte string from the front of `bytes`.
/// The declared body length is bounded before its body is buffered.
pub fn parsePrefix(bytes: []const u8, max_body_bytes: usize) Prefix {
    var prefix: PrefixReader = .{};
    return switch (prefix.scan(bytes, max_body_bytes)) {
        .prefix => .incomplete,
        .malformed => .malformed,
        .too_large => .too_large,
        .colon => {
            if (bytes.len - prefix.used < prefix.length) return .incomplete;
            return .{ .decoded = .{
                .body = bytes[prefix.used..][0..prefix.length],
                .consumed = prefix.used + prefix.length,
            } };
        },
    };
}

/// A complete or refused frame can be processed even when the stream
/// ends partway through a later frame.
pub const StreamEnd = struct {
    ready: bool = false,
    cut: bool = false,
};

/// Scan the retained tail and any later reads without joining their storage.
pub fn streamEnd(parts: []const []const u8, max_body_bytes: usize) StreamEnd {
    return scanFrames(parts, max_body_bytes, .all);
}

/// A failed transport owes any complete or refused input. Nothing after
/// the first such frame can change that answer.
pub fn firstFrameReady(parts: []const []const u8, max_body_bytes: usize) bool {
    return scanFrames(parts, max_body_bytes, .first).ready;
}

fn scanFrames(parts: []const []const u8, max_body_bytes: usize, comptime scope: enum { first, all }) StreamEnd {
    var ready = false;
    var body_left: usize = 0;
    var prefix: PrefixReader = .{};
    for (parts) |part| {
        var rest = part;
        while (rest.len != 0) {
            if (scope == .first and ready) return .{ .ready = true };
            if (body_left != 0) {
                const skip = @min(body_left, rest.len);
                body_left -= skip;
                if (body_left == 0) ready = true;
                rest = rest[skip..];
                continue;
            }
            const before = prefix.used;
            switch (prefix.scan(rest, max_body_bytes)) {
                .prefix => break,
                .malformed, .too_large => return .{ .ready = true },
                .colon => {
                    rest = rest[prefix.used - before ..];
                    body_left = prefix.length;
                    if (body_left == 0) ready = true;
                    prefix = .{};
                },
            }
        }
    }
    return .{ .ready = ready, .cut = body_left != 0 or prefix.used != 0 };
}

/// Copy into `head` the front of the first frame's body, read across `parts`
/// without joining them. The result is as many bytes of that body as `parts`
/// hold and `head` has room for, and empty while the prefix is unfinished or
/// refused.
pub fn firstBodyHead(parts: []const []const u8, max_body_bytes: usize, head: []u8) []const u8 {
    var prefix: PrefixReader = .{};
    var want: ?usize = null;
    var len: usize = 0;
    for (parts) |part| {
        var rest = part;
        if (want == null) {
            const before = prefix.used;
            switch (prefix.scan(rest, max_body_bytes)) {
                .prefix => continue,
                .malformed, .too_large => return head[0..0],
                .colon => {
                    rest = rest[prefix.used - before ..];
                    want = @min(prefix.length, head.len);
                },
            }
        }
        const take = @min(want.? - len, rest.len);
        @memcpy(head[len..][0..take], rest[0..take]);
        len += take;
    }
    return head[0..len];
}

/// The bytes the first frame of `parts` takes whole, prefix and body. Null
/// while its prefix is unfinished or refused.
pub fn firstFrameBytes(parts: []const []const u8, max_body_bytes: usize) ?usize {
    var prefix: PrefixReader = .{};
    for (parts) |part| {
        switch (prefix.scan(part, max_body_bytes)) {
            .prefix => continue,
            .malformed, .too_large => return null,
            .colon => return prefix.used + prefix.length,
        }
    }
    return null;
}

/// How far a chunk completes the frame a spill holds the front of.
pub const Completed = union(enum) {
    /// Every byte of the chunk was absorbed and the frame is still incomplete.
    waiting,
    /// The frame is whole and the first `used` bytes of the chunk belong to
    /// it. `body` borrows the chunk when the spill held the bare prefix and
    /// the chunk carried the whole body, and the spill otherwise, so it is
    /// valid until either changes.
    frame: struct { body: []const u8, used: usize },
    /// The caller's ordinary parse of the spill decides: it already started
    /// with a whole frame, or its prefix is malformed or over the cap. The
    /// payload counts the chunk bytes the spill absorbed finding that out.
    parse: usize,
};

/// Take from `chunk` only the bytes that complete the frame `spill` holds the
/// front of. The spill never absorbs a byte behind that frame, and it absorbs
/// no body byte when it holds the bare prefix and the chunk carries the whole
/// body. An allocation refusal leaves the spill's bytes as they were on entry.
/// The caller records `spill.len` before the call to roll back a later refusal
/// with `Spill.truncate`.
pub fn completeFirstFrame(
    spill: *Spill,
    allocator: std.mem.Allocator,
    chunk: []const u8,
    max_body_bytes: usize,
) std.mem.Allocator.Error!Completed {
    return complete(spill, allocator, chunk, max_body_bytes, .borrow);
}

/// A blocking reader must keep a contiguous envelope across pump calls.
/// Return exactly the bytes it can discard after storing this frame.
pub fn absorbFirstFrame(
    spill: *Spill,
    allocator: std.mem.Allocator,
    chunk: []const u8,
    max_body_bytes: usize,
) std.mem.Allocator.Error!usize {
    return switch (try complete(spill, allocator, chunk, max_body_bytes, .store)) {
        .waiting => chunk.len,
        .parse => |used| used,
        .frame => |frame| frame.used,
    };
}

fn complete(
    spill: *Spill,
    allocator: std.mem.Allocator,
    chunk: []const u8,
    max_body_bytes: usize,
    comptime body: enum { borrow, store },
) std.mem.Allocator.Error!Completed {
    const mark = spill.len;
    errdefer spill.truncate(mark);
    var used: usize = 0;
    var prefix: PrefixReader = .{};
    var status = prefix.scan(spill.bytes(), max_body_bytes);
    if (status == .prefix) {
        if (chunk.len == 0) return .waiting;
        status = prefix.scan(chunk, max_body_bytes);
        // At maximum width the next byte either ends the prefix or fails.
        std.debug.assert(prefix.used <= prefix_buffer_bytes);
        used = prefix.used - mark;
        try spill.ensureUnusedCapacityPrecise(allocator, prefix_buffer_bytes - mark);
        spill.absorbBytesAssumeCapacity(chunk[0..used]);
    }
    switch (status) {
        .prefix => return .waiting,
        .malformed, .too_large => return .{ .parse = used },
        .colon => {
            const lacking = prefix.length -| (spill.len - prefix.used);
            // A whole frame on entry is the caller's to parse. One the chunk
            // just completed has an empty body.
            if (lacking == 0 and used == 0) return .{ .parse = 0 };
            const room = chunk.len - used;
            if (body == .borrow and spill.len == prefix.used and room >= lacking) {
                return .{ .frame = .{ .body = chunk[used..][0..lacking], .used = used + lacking } };
            }
            const take = @min(lacking, room);
            // Only the declared frame can use this reservation. Grow in
            // proportion to received bytes even for a very large declaration.
            try spill.ensureUnusedCapacityBounded(allocator, take, prefix.used +| prefix.length);
            spill.absorbBytesAssumeCapacity(chunk[used..][0..take]);
            used += take;
            if (take < lacking) return .waiting;
            return .{ .frame = .{ .body = spill.bytes()[prefix.used..], .used = used } };
        },
    }
}

/// Render the canonical prefix for a body of `length` bytes into caller-owned
/// storage. The returned slice remains valid while `buf` does.
pub fn renderPrefix(buf: *[prefix_buffer_bytes]u8, length: usize) []const u8 {
    const digits = decimal.width(length);
    decimal.fill(buf[0..digits], length);
    buf[digits] = ':';
    return buf[0 .. digits + 1];
}
