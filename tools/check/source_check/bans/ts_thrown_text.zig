//! TypeScript binding: one module turns a thrown value into text.

const bans = @import("../bans.zig");
const Ban = bans.Ban;

/// A value a behavior or a callback throws can refuse conversion to text: a
/// null-prototype object, a revoked proxy, an `Error` whose `message` getter
/// throws. Formatting one on a failure path throws again and skips what the
/// path owed, a broken answer or an error code returned to the library.
/// `runtime/thrown.ts` converts inside a `try`, so every other file asks it.
pub const rows: []const Ban = &.{
    .{
        .where = .{ .tree = .{
            .dir = "bindings/ts",
            .suffixes = &.{".ts"},
            .skip_dirs = &.{"test/"},
            .exclude = &.{"bindings/ts/runtime/thrown.ts"},
        } },
        .kind = .forbid,
        .needles = &.{ ".message : String(", "String(error)", "String(err)", "String(e)", "String(cause)", "String(failure)" },
        .check = "ts-thrown-text",
        .why = "format a caught value through thrownMessage, thrownText, or describeThrown in runtime/thrown.ts, which cannot throw again",
    },
};
