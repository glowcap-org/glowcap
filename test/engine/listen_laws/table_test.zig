//! Exercise real next-profile admission and rollback. The comparison covers
//! a live imported promise. The answer path and position reuse stay in the
//! session resolver scenarios.
const std = @import("std");
const model = @import("model");
const Session = @import("session").Session;

test "every reachable subscription and listen mode agrees with Bend" {
    var table: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer table.deinit();
    for ([_]?model.ListenMode{ null, .shortening_only, .shortening_or_settling }) |first| {
        var s = Session.initWith(std.testing.allocator, .{ .captp_version = .next });
        defer s.deinit();
        try s.registerImport(.from(7));
        _ = try s.nominateShorteningResolver(.from(7));
        try s.registerExport(.from(9));
        var message = model.Message{ .listen = .{
            .target = .{ .far = model.FarRef.promise(7) },
            .listener = .{ .near = model.NearRef.object(9) },
            .mode = first orelse .shortening_only,
        } };
        if (first != null) try s.recordSend(message);
        try table.writer.print("{d}", .{s.findImportedPromise(.from(7)).?.sent_listen_modes});
        for (std.enums.values(model.ListenMode)) |mode| {
            message.listen.mode = mode;
            const references = s.exportRefcount(.from(9));
            const admitted = if (s.recordSend(message)) true else |err| switch (err) {
                error.UnexpectedMessage => false,
                else => return err,
            };
            const reserved = s.findImportedPromise(.from(7)).?.sent_listen_modes;
            if (admitted) s.retractPreparedListen(message);
            try std.testing.expectEqual(references, s.exportRefcount(.from(9)));
            try table.writer.print(" {c}{d}{d}", .{
                @as(u8, if (admitted) '+' else '-'),
                reserved,
                s.findImportedPromise(.from(7)).?.sent_listen_modes,
            });
        }
        try table.writer.writeByte('\n');
    }
    try std.testing.expectEqualStrings(@embedFile("bend_table"), table.written());
}
