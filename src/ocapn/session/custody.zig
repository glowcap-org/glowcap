//! Custody of our exports named by a tree held outside the Session's stores:
//! a Node-staged payload before it records its mentions, a waiting event, a
//! message queued for a local actor. The partner's release alone frees a
//! projected actor's row and leaves a settled projection unrooted, and the
//! next mint takes the position, so each occurrence in such a tree holds its
//! row. The hold is local ownership, never a wire grant. A tree inside the
//! stores holds actors through `ExportTable` and projections through the
//! collector's trace (`local_promise_gc.zig`), which a count would defeat.

const std = @import("std");
const model = @import("model");
const local_promise = @import("local_promise.zig");
const Session = @import("mod.zig").Session;

pub const Custody = struct {
    pub const Change = enum { retain, release };

    /// Slab index of a single validated export in the arguments. A replay
    /// can rewrite its arguments and must walk the resulting tree instead.
    pub const ArgumentExport = enum(u32) {
        walk = @import("position_slab.zig").none,
        _,
    };

    /// The way back to the Session for a holder that can outlive it. The
    /// Session owns one reference and severs the link at teardown, and each
    /// holder owns another. The last owner frees it.
    pub const Link = struct {
        owners: usize = 1,
        state: ?*Session,
        allocator: std.mem.Allocator,

        pub fn drop(self: *Link) void {
            self.owners -= 1;
            if (self.owners == 0) self.allocator.destroy(self);
        }
    };

    /// The Session's link, created before its first row that takes custody.
    pub fn link(owner: *Session) !*Link {
        if (owner.custody_link) |existing| return existing;
        const created = try owner.allocator.create(Link);
        created.* = .{ .state = owner, .allocator = owner.allocator };
        owner.custody_link = created;
        return created;
    }

    pub fn sever(owner: *Session) void {
        const held = owner.custody_link orelse return;
        owner.custody_link = null;
        held.state = null;
        held.drop();
    }

    /// Whether any row takes custody, so a holder of none skips its walk.
    pub fn active(owner: *const Session) bool {
        return owner.exports.projected_count != 0 or owner.local_promises != null;
    }

    /// Whether an owned tree names a row that takes custody.
    pub fn names(owner: *const Session, args: []const model.Argument) bool {
        if (!active(owner)) return false;
        return model.anyReference(args, owner, struct {
            fn visit(state: *const Session, reference: model.Reference) bool {
                const position = reference.exportPosition() orelse return false;
                return state.exports.takesCustody(position);
            }
        }.visit);
    }

    /// Apply one occurrence's change to the row at `position`, and report
    /// whether that row takes custody. `stamp` is the holder's admission
    /// stamp: a row minted after it took the position from one the tree
    /// named, and is no part of this tree. A failed turn may revoke its
    /// fresh, unshared Host projection before withdrawing the provisional Node
    /// payload. Turn abort is synchronous, so that payload cannot publish, and
    /// its release finds no row to change.
    pub fn update(owner: *Session, position: model.ExportPosition, stamp: u64, comptime change: Change) bool {
        const row = owner.exports.mintedRowPtr(position) orelse return false;
        const projection = switch (row.purpose) {
            .projected_actor => return owner.exports.updateActorRow(position, row, stamp, change),
            .local_promise_answer => |*projection| projection,
            else => return false,
        };
        // Every projection mints a stamped answer. If nothing was minted
        // since admission, the position cannot have been reused.
        if (stamp != owner.store_stamp_counter) {
            const answer = owner.inbound_answers.getPtr(projection.name()) orelse unreachable;
            if (answer.row_id > stamp) return false;
        }
        // A count that reaches its ceiling stays there: the row is held for
        // the Session's life, which costs one row and can free none early.
        const pinned = std.math.maxInt(@TypeOf(projection.outside_owners));
        if (projection.outside_owners == pinned) return true;
        switch (change) {
            .retain => projection.outside_owners += 1,
            .release => {
                std.debug.assert(projection.outside_owners != 0);
                projection.outside_owners -= 1;
            },
        }
        return true;
    }

    pub fn updateIn(owner: *Session, args: []const model.Argument, stamp: u64, comptime change: Change) void {
        if (!active(owner)) return;
        updateTree(owner, args, stamp, change, update);
    }

    /// Visit every occurrence of our exports in the trees under `args` and
    /// apply `updateRow(owner, position, stamp, change)` to each. The row
    /// operation decides which rows take custody.
    pub fn updateTree(
        owner: anytype,
        args: []const model.Argument,
        stamp: u64,
        comptime change: Change,
        comptime updateRow: anytype,
    ) void {
        const Visit = struct {
            owner: @TypeOf(owner),
            stamp: u64,

            fn apply(ctx: @This(), reference: model.Reference) bool {
                if (reference.exportPosition()) |position| _ = updateRow(ctx.owner, position, ctx.stamp, change);
                return false;
            }
        };
        _ = model.anyReference(args, Visit{ .owner = owner, .stamp = stamp }, Visit.apply);
    }

    /// A synchronous owner temporarily holds trees outside Session stores.
    /// Only the outermost pause resumes collection after those trees transfer
    /// or retire. Sessions without local projections keep their inactive path.
    pub const CollectionPause = struct {
        resumes: bool,

        pub fn deinit(self: CollectionPause, owner: *Session) void {
            if (!self.resumes) return;
            // Collection alone frees the registry, and it waits while deferred.
            const registry = owner.local_promises.?;
            std.debug.assert(registry.state == .deferred);
            registry.state = .active;
            local_promise.collect(owner);
        }
    };

    pub fn pauseCollection(owner: *Session) CollectionPause {
        const registry = owner.local_promises orelse return .{ .resumes = false };
        const resumes = registry.state == .active;
        if (resumes) registry.state = .deferred;
        return .{ .resumes = resumes };
    }
};
