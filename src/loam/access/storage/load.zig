//! One explicit read submission, retaining ownership until exact completion.
const std = @import("std");
const loam = @import("loam_core");

pub const Load = struct {
    pending: ?loam.Read = null,
    failure: ?anyerror = null,

    pub const Step = union(enum) { ready: loam.Lease, read: loam.Read, waiting };
    pub const Row = struct {
        view: loam.RecordView,
        source: union(enum) { staged: ?u64, committed: loam.Lease },

        /// Restaging preserves the first proposal's precondition, including
        /// null for a new record. A committed row starts at its own revision.
        pub fn expected(self: *const Row) ?u64 {
            return switch (self.source) {
                .staged => |revision| revision,
                .committed => self.view.revision,
            };
        }

        pub fn release(self: *const Row, store: *loam.Store) void {
            if (self.source == .committed) store.release(self.source.committed) catch unreachable;
        }
    };
    pub const Resolved = union(enum) { ready: Row, read: loam.Read, waiting };

    /// Borrow a proposal for synchronous use or own one transient committed
    /// lease. Release a ready row before staging or advancing its transaction.
    pub fn resolve(self: *Load, store: *loam.Store, id: loam.ObjectId) !Resolved {
        if (self.failure) |err| return err;
        if (self.pending != null) return .waiting;
        if (try store.proposed(id)) |proposal| return .{ .ready = .{
            .view = proposal.view,
            .source = .{ .staged = proposal.expected },
        } };
        return switch (try self.acquire(store, id)) {
            .read => |request| .{ .read = request },
            .waiting => .waiting,
            .ready => |lease| result: {
                errdefer store.release(lease) catch unreachable;
                break :result .{ .ready = .{ .view = try store.currentView(lease), .source = .{ .committed = lease } } };
            },
        };
    }

    pub fn acquire(self: *Load, store: *loam.Store, id: loam.ObjectId) !Step {
        if (self.failure) |err| return err;
        if (self.pending != null) return .waiting;
        const result = store.acquire(id) catch |err| switch (err) {
            error.PendingRead => return .waiting,
            else => return err,
        };
        return switch (result) {
            .ready => |lease| .{ .ready = lease },
            .read => |read| blk: {
                self.pending = read;
                break :blk .{ .read = read };
            },
        };
    }

    pub fn complete(self: *Load, store: *loam.Store, ticket: loam.Ticket, result: loam.ReadResult) !void {
        const pending = self.pending orelse return error.StaleCompletion;
        if (!std.meta.eql(pending.ticket, ticket)) return error.StaleCompletion;
        self.pending = null;
        store.completeRead(ticket, result) catch |err| {
            self.failure = err;
            return err;
        };
    }

    pub fn cancel(self: *Load, store: *loam.Store) !void {
        if (self.pending) |pending| try store.cancelRead(pending.ticket);
    }
};
