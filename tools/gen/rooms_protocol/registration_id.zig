//! The text form of a directory-issued registration id.
const std = @import("std");

pub const length: usize = 36;
pub const dashes = [_]usize{ 8, 13, 18, 23 };
pub const version_at: usize = 14;
pub const versions = "12345678";
pub const variant_at: usize = 19;
pub const variants = "89ab";

fn isDash(at: usize) bool {
    return std.mem.findScalar(usize, &dashes, at) != null;
}

fn isHex(at: usize) bool {
    return !isDash(at) and at != version_at and at != variant_at;
}

/// The same form as one regular expression over lowercase hex. The reader
/// applies its language's case-insensitive flag.
pub fn writePattern(out: *std.ArrayList(u8), gpa: std.mem.Allocator) !void {
    try out.append(gpa, '^');
    var at: usize = 0;
    while (at < length) {
        if (isDash(at)) {
            try out.append(gpa, '-');
            at += 1;
        } else if (at == version_at) {
            try out.print(gpa, "[{s}]", .{versions});
            at += 1;
        } else if (at == variant_at) {
            try out.print(gpa, "[{s}]", .{variants});
            at += 1;
        } else {
            var run: usize = 0;
            while (at + run < length and isHex(at + run)) run += 1;
            try out.print(gpa, "[0-9a-f]{{{d}}}", .{run});
            at += run;
        }
    }
    try out.append(gpa, '$');
}

test "the registration id form composes into the pattern every reader held" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    try writePattern(&out, std.testing.allocator);
    try std.testing.expectEqualStrings(
        "^[0-9a-f]{8}-[0-9a-f]{4}-[12345678][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$",
        out.items,
    );
}
