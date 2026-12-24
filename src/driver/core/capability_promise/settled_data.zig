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
    elements: usize,
    /// The leaf bytes a send may still read through. A lowering borrows a
    /// leaf's bytes however often it reads them, and the engine then copies or
    /// encodes every mention, so a short value could cost a send one settled
    /// byte string many times over.
    bytes: usize,

    /// The room of a lift or a search. An element takes at least one byte of
    /// a frame, so a value past the frame cap in elements could arrive in no
    /// frame this Host accepts. The bytes are not this room's to bound: a lift
    /// charges each copy to its session (`max_lifted_answer_bytes`), and a
    /// search copies nothing.
    pub fn init(host: *const Host) Room {
        return .{ .elements = host.opts.limits.max_frame_bytes, .bytes = std.math.maxInt(usize) };
    }

    /// The room of a send. A Peer refuses a send that retains more bytes than
    /// its outbound waterline, however long the caller waits. Leaf bytes past
    /// it are refused here instead, before anything copies them.
    pub fn forSend(host: *const Host) Room {
        return .{ .elements = host.opts.limits.max_frame_bytes, .bytes = host.opts.outboundHighWaterBytes() };
    }

    /// Read through one more promise to `data`, which its row already holds: the
    /// check and the charge as one step. A caller that builds the data between
    /// the two takes them apart.
    pub fn read(self: *Room, data: *const Value) error{ValueTooLarge}!void {
        try self.open();
        self.spend(data);
    }

    /// Whether the walk may read through one more promise. A walk with any
    /// room left reads the next data whole, so one settled value of any size
    /// is read and nothing follows the read that spent the room.
    pub fn open(self: *const Room) error{ValueTooLarge}!void {
        if (self.elements == 0 or self.bytes == 0) return error.ValueTooLarge;
    }

    /// Charge the data just read. Each read costs at least one element, so a
    /// walk through empty data ends too.
    pub fn spend(self: *Room, data: *const Value) void {
        self.spendTree(data);
    }

    /// Charge one value's own tree: the value and every item below it as an
    /// element each, and the bytes its leaves, tags, and keys hold. A promise
    /// inside counts as one element, whatever it settled to. The recursion is
    /// bounded because every owner of a `Value` holds it to `Value.max_depth`.
    fn spendTree(self: *Room, value: *const Value) void {
        self.elements -|= 1;
        switch (value.*) {
            .bytes, .symbol, .string, .keyword => |leaf| self.bytes -|= leaf.len,
            .@"error" => |reason| self.bytes -|= reason.message.len,
            .big_integer => |big| self.bytes -|= big.digits.len,
            .integers => |words| self.elements -|= words.len,
            .list, .set => |items| for (items) |*item| self.spendTree(item),
            .tagged => |tagged| {
                self.bytes -|= tagged.tag.len;
                for (tagged.value) |*item| self.spendTree(item);
            },
            .@"struct" => |entries| for (entries) |*entry| {
                self.bytes -|= entry.key.len;
                self.spendTree(&entry.value);
            },
            .capability, .integer, .boolean, .void, .float64 => {},
        }
    }
};

/// One read of a value as what a send would lower, allocating and copying
/// nothing.
pub const Reading = struct {
    host: *Host,
    room: *Room,

    pub const Refusal = error{ ValueTooDeep, ValueTooLarge };

    /// Whether `data` fits at `depth` once every promise inside it that
    /// settled to data is read as that data. Each promise read through sits
    /// inside a container, so the depth bounds the promises on one path too.
    pub fn fits(self: Reading, data: *const Value, depth: usize) Refusal!void {
        switch (data.*) {
            .capability => |ref| {
                const target = self.host.capabilities.resolve(ref) orelse return;
                if (target != .deferred) return;
                const inner = capability_promise.settledData(self.host, target.deferred) orelse return;
                try self.room.read(inner);
                try self.fits(inner, depth);
            },
            .integers => if (!model.mayHoldItems(depth)) return error.ValueTooDeep,
            .list, .set => |items| {
                if (!model.mayHoldItems(depth)) return error.ValueTooDeep;
                for (items) |*item| try self.fits(item, depth + 1);
            },
            .tagged => |tagged| {
                if (!model.mayHoldItems(depth)) return error.ValueTooDeep;
                for (tagged.value) |*item| try self.fits(item, depth + 1);
            },
            .@"struct" => |entries| {
                if (!model.mayHoldItems(depth)) return error.ValueTooDeep;
                for (entries) |*entry| try self.fits(&entry.value, depth + 1);
            },
            .bytes, .symbol, .@"error", .string, .integer, .boolean, .void, .float64, .keyword, .big_integer => {},
        }
    }
};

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
        return model.max_value_depth + self.host.opts.limits.max_resolution_chain;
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
/// room cannot show the data is free of `id`, so it refuses too. Every
/// settle to data passes here before anything projects or fulfills with it,
/// so no row holds itself through its own data. Depth is no part of this:
/// data too deep for the place a value holds it is refused where it is read.
pub fn refusal(self: *const Host, id: capability.PromiseId, data: *const Value) ?[]const u8 {
    var search: Search = .{ .host = self, .room = .init(self), .closing = id };
    search.walk(data, 0) catch |err| return switch (err) {
        error.ResolutionCycle => engine.resolution_chain.cycle_message,
        error.ChainTooLong => engine.resolution_chain.chain_limit_message,
        error.ValueTooLarge => @errorName(err),
    };
    return null;
}
