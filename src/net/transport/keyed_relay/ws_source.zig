//! CapTP-facing byte-source shim over a keyed-relay WebSocket stream.

const std = @import("std");

pub fn Source(comptime RelayStream: type) type {
    return struct {
        rs: *RelayStream,

        pub fn readSome(self: @This(), dest: []u8) std.Io.Reader.Error!usize {
            return self.rs.readSome(dest);
        }

        pub fn writeAll(self: @This(), bytes: []const u8) std.Io.Writer.Error!void {
            return self.rs.writeData(bytes);
        }

        pub fn flush(self: @This()) std.Io.Writer.Error!void {
            return self.rs.flush();
        }
    };
}
