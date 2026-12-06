//! An error value carried out of the compilation that numbered it. Each static
//! archive is its own Zig compilation with its own error numbering, so an
//! error one archive writes into shared memory names a different error in the
//! archive that reads it. A carried error keeps the exact name and the
//! identity of its compilation, and the reader recovers its own error from
//! them. `refuseErrorValues` holds shared state to this form at compile time.
const std = @import("std");

// Address identity distinguishes the error numbering of separately compiled
// archives. Mutable storage prevents constant merging. Its value is unused.
var compilation: u8 = 0;

pub const CarriedError = struct {
    /// The exact error name, static in the compilation that carried it.
    name_text: [*:0]const u8,
    /// Identifies the compilation that numbered `ordinal`.
    compilation: *const anyopaque,
    ordinal: u16,

    /// Carry `err` as this compilation numbers it.
    pub fn of(err: anyerror) CarriedError {
        return .{ .name_text = @errorName(err).ptr, .compilation = &compilation, .ordinal = @intFromError(err) };
    }

    pub fn name(self: CarriedError) [:0]const u8 {
        return std.mem.span(self.name_text);
    }

    /// The error itself when this compilation numbered it, read from the
    /// ordinal with no text compared. Null when another compilation did.
    pub fn local(self: CarriedError) ?anyerror {
        const here: *const anyopaque = &compilation;
        if (self.compilation != here) return null;
        return @errorFromInt(self.ordinal);
    }

    /// The member of `Set` this error is in the reader's compilation, or null
    /// when `Set` has none. It reads the ordinal when this compilation
    /// carried the error and compares the name only when another did.
    pub fn memberOf(self: CarriedError, comptime Set: type) ?Set {
        const err = self.local() orelse return self.within(Set);
        inline for (@typeInfo(Set).error_set.error_names.?) |listed| {
            if (err == @field(Set, listed)) return @field(Set, listed);
        }
        return null;
    }

    /// The member of `Set` with this name, or null when `Set` has none. It
    /// compares text, so a reader calls it only on a failure path and only
    /// after `local` returned null.
    pub fn within(self: CarriedError, comptime Set: type) ?Set {
        const wanted = self.name();
        inline for (@typeInfo(Set).error_set.error_names.?) |member| {
            if (std.mem.eql(u8, member, wanted)) return @field(Set, member);
        }
        return null;
    }
};

/// The name of one error, or none, for a record that names a failure and
/// never decides on it. `@errorName` text is static in the archive that named
/// it, so one pointer holds it for as long as that archive stays loaded.
pub const ErrorName = struct {
    text: ?[*:0]const u8 = null,

    pub const none: ErrorName = .{};

    pub fn of(err: anyerror) ErrorName {
        return .{ .text = @errorName(err).ptr };
    }

    pub fn name(self: ErrorName) ?[:0]const u8 {
        return if (self.text) |text| std.mem.span(text) else null;
    }
};

/// Refuse at compile time a type that holds an error set or an error union at
/// any depth: through fields, payloads, optionals, arrays, and pointers. Apply
/// it to state one compilation writes and another reads.
pub fn refuseErrorValues(comptime T: type) void {
    comptime {
        @setEvalBranchQuota(100_000);
        if (errorPath(T, &.{})) |path| @compileError(@typeName(T) ++ " holds an error value at " ++ path);
    }
}

fn errorPath(comptime T: type, comptime seen: []const type) ?[]const u8 {
    for (seen) |visited| if (visited == T) return null;
    const next = seen ++ [_]type{T};
    return switch (@typeInfo(T)) {
        .error_set, .error_union => @typeName(T),
        .optional => |optional| errorPath(optional.child, next),
        .array => |array| errorPath(array.child, next),
        .pointer => |pointer| errorPath(pointer.child, next),
        .@"struct" => |layout| fieldPath(layout.field_names, layout.field_types, next),
        .@"union" => |layout| fieldPath(layout.field_names, layout.field_types, next),
        else => null,
    };
}

fn fieldPath(comptime names: []const [:0]const u8, comptime types: []const type, comptime seen: []const type) ?[]const u8 {
    for (names, types) |field, Field| {
        if (errorPath(Field, seen)) |path| return field ++ "." ++ path;
    }
    return null;
}
