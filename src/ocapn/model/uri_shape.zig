//! Allocation-free RFC 3986 decomposition for OCapN URI forms.
//!
//! Zig's generic URI reader treats every reg-name authority as a DNS hostname
//! and rejects an encoded authority beyond its network-hostname ceiling. OCapN's
//! authority is not a DNS hostname: it is an arbitrary percent-encoded
//! designator followed by a transport symbol. This reader owns the narrower
//! shape OCapN needs without importing that unrelated DNS limit.

const std = @import("std");

pub const Error = error{
    MalformedPercentEncoding,
    UnsupportedUriComponent,
    UriParseError,
};

pub const View = struct {
    scheme: []const u8,
    authority: []const u8,
    path: []const u8,
    query: ?[]const u8,
};

pub fn inspect(text: []const u8) Error!View {
    try validatePercentEncoding(text);

    const colon = std.mem.findScalar(u8, text, ':') orelse return error.UriParseError;
    const scheme = text[0..colon];
    if (!validScheme(scheme)) return error.UriParseError;

    const authority_start = colon + 1;
    if (!std.mem.startsWith(u8, text[authority_start..], "//"))
        return error.UriParseError;
    const host_start = authority_start + 2;
    const host_end = std.mem.findAnyPos(u8, text, host_start, "/?#") orelse text.len;
    const authority = text[host_start..host_end];
    if (authority.len == 0) return error.UriParseError;
    if (std.mem.findAny(u8, authority, "@:") != null)
        return error.UnsupportedUriComponent;

    const fragment = std.mem.findScalarPos(u8, text, host_end, '#');
    if (fragment != null) return error.UnsupportedUriComponent;

    const query_mark = std.mem.findScalarPos(u8, text, host_end, '?');
    const path_end = query_mark orelse text.len;
    const path = text[host_end..path_end];
    const query = if (query_mark) |at| text[at + 1 ..] else null;
    return .{
        .scheme = scheme,
        .authority = authority,
        .path = path,
        .query = query,
    };
}

fn validScheme(scheme: []const u8) bool {
    if (scheme.len == 0 or !std.ascii.isAlphabetic(scheme[0])) return false;
    for (scheme[1..]) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '+' and byte != '-' and byte != '.')
            return false;
    }
    return true;
}

/// One decoded byte at `at`, advancing past it. Every span that reaches here
/// came through `inspect` or `validatePercentEncoding`, which refuse a `%`
/// without two hex digits behind it, so the escape branch is the only one a
/// validated span takes. The
/// decoder still checks the two digits itself: a span that skipped that gate
/// reads a bad or truncated escape as the literal `%` instead of slicing past
/// the end, so this function is total and no caller has to remember the gate.
pub fn decodedByte(bytes: []const u8, at: *usize) u8 {
    const byte = bytes[at.*];
    if (byte == '%' and at.* + 2 < bytes.len) {
        const high = std.fmt.charToDigit(bytes[at.* + 1], 16) catch null;
        const low = std.fmt.charToDigit(bytes[at.* + 2], 16) catch null;
        if (high != null and low != null) {
            at.* += 3;
            return (high.? << 4) | low.?;
        }
    }
    at.* += 1;
    return byte;
}

/// Whether two spans decode to the same bytes, with no decoding allocated.
pub fn decodedEqual(left: []const u8, right: []const u8) bool {
    var left_at: usize = 0;
    var right_at: usize = 0;
    while (left_at < left.len and right_at < right.len) {
        if (decodedByte(left, &left_at) != decodedByte(right, &right_at)) return false;
    }
    return left_at == left.len and right_at == right.len;
}

/// Whether `bytes` decodes to UTF-8, with no decoding allocated. A raw
/// delimiter is one whole character, so a span checked whole agrees with its
/// delimited parts checked one by one.
pub fn decodedIsUtf8(bytes: []const u8) bool {
    var at: usize = 0;
    while (at < bytes.len) {
        var sequence: [4]u8 = undefined;
        sequence[0] = decodedByte(bytes, &at);
        const len = std.unicode.utf8ByteSequenceLength(sequence[0]) catch return false;
        for (sequence[1..len]) |*byte| {
            if (at == bytes.len) return false;
            byte.* = decodedByte(bytes, &at);
        }
        if (!std.unicode.utf8ValidateSlice(sequence[0..len])) return false;
    }
    return true;
}

/// How many bytes `bytes` decodes to.
pub fn decodedLen(bytes: []const u8) usize {
    var at: usize = 0;
    var len: usize = 0;
    while (at < bytes.len) : (len += 1) _ = decodedByte(bytes, &at);
    return len;
}

pub fn validatePercentEncoding(bytes: []const u8) Error!void {
    var at: usize = 0;
    while (at < bytes.len) : (at += 1) {
        if (bytes[at] != '%') continue;
        if (at + 2 >= bytes.len or !std.ascii.isHex(bytes[at + 1]) or !std.ascii.isHex(bytes[at + 2]))
            return error.MalformedPercentEncoding;
        at += 2;
    }
}
