//! Settled data read through the promise that holds it (ADR-0068).
//!
//! A promise that settled to data is that data wherever a value holds the
//! promise, so a walk that meets one continues inside its data at the depth
//! the promise sits. A promise inside data can settle after the data was
//! accepted, and two items can name one promise, so what a value stands for
//! can grow without the value changing and can be far larger than the rows
//! that hold it. No settlement can bound that, so every walk that reads
//! through carries the bounds here: the depth of the value it reads for, and
//! a `Room` shared by the whole walk.

const std = @import("std");

const engine = @import("engine");
const model = @import("model");

const capability = @import("../capability.zig");
const capability_promise = @import("../capability_promise.zig");
const host_mod = @import("../host.zig");
const promise_chain = @import("chain.zig");
const promise_row = @import("row.zig");
const value_mod = @import("../value.zig");

const Host = host_mod.Host;
const Row = promise_row.Row;
const Value = value_mod.Value;

/// How much settled data one lift, lowering, or check may still read through.
pub const Room = struct {
    /// An element takes at least one byte of a frame, so a value past the
    /// frame cap in elements could arrive in no frame this Host accepts.
    elements: usize,
    /// The leaf bytes the walk may still read through. A leaf is copied or
    /// encoded once for every mention of the promise that holds it, so a short
    /// value could cost one settled byte string many times over.
    bytes: usize,

    /// The room of a lift. The session bounds what the copies hold
    /// (`max_lifted_answer_bytes`) and gets back the charge of a copy that
    /// fails, so the same bound here holds what one lift copies, kept or not.
    pub fn forLift(host: *const Host) Room {
        return .{ .elements = host.opts.limits.max_frame_bytes, .bytes = host.opts.limits.max_lifted_answer_bytes };
    }

    /// The room of a search, which copies nothing.
    fn forSearch(host: *const Host) Room {
        return .{ .elements = host.opts.limits.max_frame_bytes, .bytes = std.math.maxInt(usize) };
    }

    /// The room of a send. A Peer refuses a send that retains more bytes than
    /// its outbound waterline, however long the caller waits. Leaf bytes past
    /// it are refused here instead, before anything copies them.
    pub fn forSend(host: *const Host) Room {
        return .{ .elements = host.opts.limits.max_frame_bytes, .bytes = host.opts.outboundHighWaterBytes() };
    }

    /// Read through one more promise to `data`: the `Value` its row holds, or
    /// the `model.Argument` its answer stored. Every read through a promise
    /// passes here before it walks the data, so a walk that then fails has
    /// paid for what it read. A walk with any room left reads the next data
    /// whole, so one settled value of any size is read and nothing follows the
    /// read that spent the room.
    pub fn read(self: *Room, data: anytype) error{ValueTooLarge}!void {
        if (self.elements == 0 or self.bytes == 0) return error.ValueTooLarge;
        self.spendTree(std.meta.Child(@TypeOf(data)), data);
    }

    /// Charge one value's own tree: the value and every item below it as an
    /// element each, and the bytes its leaves, tags, and keys hold. A promise
    /// inside counts as one element, whatever it settled to, so a read costs
    /// at least one element and a walk through empty data ends too. The
    /// recursion is bounded because every owner of a `Value` or a stored
    /// `Argument` holds it to `model.max_value_depth`.
    fn spendTree(self: *Room, comptime Tree: type, value: *const Tree) void {
        self.elements -|= 1;
        switch (value.*) {
            inline else => |payload| switch (@TypeOf(payload)) {
                []const u8 => self.bytes -|= payload.len,
                model.BreakReason => self.bytes -|= payload.message.len,
                model.BigInteger => self.bytes -|= payload.digits.len,
                []const i64 => self.elements -|= payload.len,
                []const Tree => for (payload) |*item| self.spendTree(Tree, item),
                @FieldType(Tree, "tagged") => {
                    self.bytes -|= payload.tag.len;
                    for (payload.value) |*item| self.spendTree(Tree, item);
                },
                @FieldType(Tree, "struct") => for (payload) |*entry| {
                    self.bytes -|= entry.key.len;
                    self.spendTree(Tree, &entry.value);
                },
                capability.Ref, model.Reference, *const model.Handoff, i64, bool, void, f64 => {},
                else => |Payload| @compileError("a settled value's room does not count " ++ @typeName(Payload)),
            },
        }
    }
};

pub const FitRefusal = error{ ValueTooDeep, ValueTooLarge };

/// Whether `data` fits at `depth` once every promise inside it that settled
/// to data is read as that data, as a send would lower it. Each promise read
/// through sits inside a container, so the depth bounds the promises on one
/// path too. It allocates and copies nothing.
pub fn fits(host: *Host, room: *Room, data: *const Value, depth: usize) FitRefusal!void {
    switch (data.*) {
        .capability => |ref| {
            const target = host.capabilities.resolve(ref) orelse return;
            if (target != .deferred) return;
            const inner = capability_promise.settledData(host, target.deferred) orelse return;
            try room.read(inner);
            try fits(host, room, inner, depth);
        },
        .integers => if (!model.mayHoldItems(depth)) return error.ValueTooDeep,
        .list, .set => |items| {
            if (!model.mayHoldItems(depth)) return error.ValueTooDeep;
            for (items) |*item| try fits(host, room, item, depth + 1);
        },
        .tagged => |tagged| {
            if (!model.mayHoldItems(depth)) return error.ValueTooDeep;
            for (tagged.value) |*item| try fits(host, room, item, depth + 1);
        },
        .@"struct" => |entries| {
            if (!model.mayHoldItems(depth)) return error.ValueTooDeep;
            for (entries) |*entry| try fits(host, room, &entry.value, depth + 1);
        },
        .bytes, .symbol, .@"error", .string, .integer, .boolean, .void, .float64, .keyword, .big_integer => {},
    }
}

/// The data a row stands for, settled or still finishing its settlement.
pub fn heldData(row: *const Row) ?*const Value {
    return switch (row.state) {
        .settling_data, .fulfilled_data => |*data| &data.value,
        .pending, .settling, .breaking, .broken, .fulfilled => null,
    };
}

/// The search for the promise about to settle inside the data it would
/// settle to.
const Search = struct {
    host: *const Host,
    room: Room,
    closing: capability.PromiseId,

    const Refusal = error{ ResolutionCycle, ChainTooLong, ValueTooLarge };

    /// How many containers and promises one path of the search may pass: a
    /// value's depth and a chain's length together. Data nested past a
    /// value's depth is read nowhere, so the bound only has to leave room for
    /// data held deep in one value and read from the root of another. It is
    /// also the bound on the recursion.
    fn reach(self: *const Search) usize {
        return model.max_value_depth +| self.host.opts.limits.max_resolution_chain;
    }

    /// Walk `data` and the data of every promise inside it, `steps` containers
    /// and promises from where the search began. A promise still finishing
    /// its settlement counts, since its data is already what it will stand
    /// for.
    fn walk(self: *Search, data: *const Value, steps: usize) Refusal!void {
        switch (data.*) {
            .capability => |ref| {
                // A chain of fulfilled promises past its bound hides where it
                // ends, so it cannot be shown to end anywhere else.
                const end = promise_chain.chainEnd(self.host, ref) orelse return error.ChainTooLong;
                const target = self.host.capabilities.resolve(end.ref) orelse return;
                if (target != .deferred) return;
                if (target.deferred == self.closing) return error.ResolutionCycle;
                const row = self.host.capability_promises.getPtr(target.deferred) orelse return;
                const inner = heldData(row) orelse return;
                // What this row reaches was searched from its first mention.
                if (row.searched == self.host.cycle_search) return;
                row.searched = self.host.cycle_search;
                try self.room.read(inner);
                try self.walk(inner, try self.step(steps));
            },
            .list, .set => |items| for (items) |*item| try self.walk(item, try self.step(steps)),
            .tagged => |tagged| for (tagged.value) |*item| try self.walk(item, try self.step(steps)),
            .@"struct" => |entries| for (entries) |*entry| try self.walk(&entry.value, try self.step(steps)),
            .bytes, .symbol, .@"error", .string, .integer, .integers, .boolean, .void, .float64, .keyword, .big_integer => {},
        }
    }

    fn step(self: *const Search, steps: usize) error{ChainTooLong}!usize {
        if (steps == self.reach()) return error.ChainTooLong;
        return steps + 1;
    }
};

/// Why `id` may not settle to `data`: the data, or the data of a promise
/// inside it, holds `id`. That is a value that holds itself, which no depth
/// fits and no release frees. A search that passes its reach or spends its
/// room cannot show the data is free of `id`, so it refuses too. The search
/// reads each promise's data once, so data that names one promise many times
/// costs its room one read. Every
/// settle to data passes here before anything projects or fulfills with it,
/// so no row holds itself through its own data. Depth is no part of this:
/// data too deep for the place a value holds it is refused where it is read.
pub fn refusal(self: *Host, id: capability.PromiseId, data: *const Value) ?[]const u8 {
    self.cycle_search +%= 1;
    if (self.cycle_search == 0) {
        // The count came round, so an old stamp could pass for this search.
        var rows = self.capability_promises.valueIterator();
        while (rows.next()) |row| row.searched = 0;
        self.cycle_search = 1;
    }
    var search: Search = .{ .host = self, .room = .forSearch(self), .closing = id };
    search.walk(data, 0) catch |err| return switch (err) {
        error.ResolutionCycle => engine.resolution_chain.cycle_message,
        error.ChainTooLong => engine.resolution_chain.chain_limit_message,
        error.ValueTooLarge => @errorName(err),
    };
    return null;
}
