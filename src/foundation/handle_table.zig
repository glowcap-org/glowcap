//! Rows a handle addresses by index, under a generation that keeps a stale
//! handle from finding a later row.
//!
//! A table keyed by handles this process mints in sequence needs no hash: a
//! handle can name its row's index outright. What keeps a dense array from
//! replacing such a map is reclamation. A freed row must not lend its handle
//! a later meaning, because a stale handle held elsewhere (a redeemed route,
//! a queued action) has to fail closed. So a handle here is one word in two
//! halves: the low half is the row's index and the high half is the
//! generation of that row, which advances every time the row is freed. A
//! lookup is a bounds check and one compare. A row freed 2^32 times would
//! hand its first handle out again, so a row whose generation wraps retires
//! instead of rejoining the free chain, and no handle is ever minted twice.
//!
//! One table mints handles (`Owner`) and owns the index space. A table in
//! another layer that keeps its own row for the same handle (`Mirror`) places
//! it under the handle it was given and shares the index space without
//! minting. A handle type is a non-exhaustive `enum(u64)`, so the zero
//! handle, whose generation is zero, names no row in either table.

const std = @import("std");

const Index = u32;
const Generation = u32;

/// Two subsets of the same rows. One allocation grows both or neither.
/// Keep each half contiguous for the standard library's word iterator.
pub const MarkPair = struct {
    const Bits = std.bit_set.Dynamic;
    const Word = Bits.MaskInt;
    const width = @bitSizeOf(Word);
    words: []Word = &.{},

    pub fn deinit(self: *MarkPair, allocator: std.mem.Allocator) void {
        allocator.free(self.words);
        self.* = .{};
    }

    /// A borrowed view. A reservation may move both halves.
    pub fn view(self: MarkPair, half: enum { first, second }) Bits {
        const len = self.words.len / 2;
        const offset = if (half == .first) 0 else len;
        return .{ .bit_length = len * width, .masks = self.words.ptr + offset };
    }

    fn reserve(self: *MarkPair, allocator: std.mem.Allocator, rows: usize) !void {
        const old = self.words.len / 2;
        const len = std.math.divCeil(usize, rows, width) catch unreachable;
        if (len <= old) return;
        const words = try allocator.realloc(self.words, 2 * len);
        @memmove(words[len..][0..old], words[old..][0..old]);
        @memset(words[old..len], 0);
        @memset(words[len + old ..], 0);
        self.words = words;
    }
};

/// Marks the end of an owner's free chain, so this index is never a row.
const none: Index = std.math.maxInt(Index);

/// The rows an owner can mint before its handle space is spent.
pub const row_limit: usize = none;

/// The row a handle names.
pub fn index(handle: anytype) Index {
    return @truncate(@backingInt(handle));
}

/// The generation of the row a handle names.
pub fn generation(handle: anytype) Generation {
    return @truncate(@backingInt(handle) >> 32);
}

fn build(comptime H: type, row: Index, row_generation: Generation) H {
    return @fromBackingInt((@as(u64, row_generation) << 32) | row);
}

fn checkHandle(comptime H: type) void {
    const info = @typeInfo(H);
    if (info != .@"enum" or info.@"enum".tag_type != u64 or info.@"enum".mode != .nonexhaustive)
        @compileError("a handle is a non-exhaustive enum(u64): " ++ @typeName(H));
}

const Role = enum { owner, mirror };

/// The table that mints handles of type `H` for values of type `V`.
pub fn Owner(comptime H: type, comptime V: type) type {
    return Table(H, V, .owner);
}

/// A table that keeps its own `V` under handles another `Owner` minted.
pub fn Mirror(comptime H: type, comptime V: type) type {
    return Table(H, V, .mirror);
}

fn Table(comptime H: type, comptime V: type, comptime role: Role) type {
    checkHandle(H);
    return struct {
        const Self = @This();

        /// A FIFO for work requested once per registration. The caller
        /// deduplicates at the source and retires a pending request when
        /// removing its row. The handle's generation lets us leave the dead
        /// entry in place without retaining or waking its former owner.
        pub const Pending = struct {
            list: std.ArrayList(H) = .empty,
            head: Index = 0,
            retired: Index = 0,

            pub fn deinit(self: *Pending, allocator: std.mem.Allocator) void {
                self.list.deinit(allocator);
                self.* = .{};
            }

            pub fn count(self: *const Pending) usize {
                return self.list.items.len - self.head - self.retired;
            }

            pub fn ensureTotalCapacity(self: *Pending, allocator: std.mem.Allocator, rows: usize) !void {
                // Leave space for churn. Otherwise at exactly full occupancy
                // a single take and requeue can move every remaining row.
                try self.list.ensureTotalCapacity(allocator, @min(row_limit, rows +| rows / 8));
            }

            pub fn push(self: *Pending, table: *const Self, handle: H) void {
                std.debug.assert(table.contains(handle));
                if (self.list.items.len == @min(row_limit, self.list.capacity)) {
                    @branchHint(.unlikely);
                    self.compact(table);
                }
                self.list.appendAssumeCapacity(handle);
            }

            /// Call once when removing a queued generation. A mirror must
            /// follow the owner's retirement before it reuses that slot.
            pub fn retire(self: *Pending) void {
                std.debug.assert(self.count() != 0);
                self.retired += 1;
                if (self.count() == 0) self.reset();
            }

            /// As with getPtr, the value borrows its row until table growth.
            pub fn take(self: *Pending, table: *Self) ?struct { handle: H, value: *V } {
                while (self.head < self.list.items.len) {
                    const handle = self.list.items[self.head];
                    self.head += 1;
                    if (table.getPtr(handle)) |value| return .{ .handle = handle, .value = value };
                    self.retired -= 1;
                }
                self.reset();
                return null;
            }

            fn reset(self: *Pending) void {
                self.list.clearRetainingCapacity();
                self.head = 0;
                self.retired = 0;
            }

            fn compact(self: *Pending, table: *const Self) void {
                if (self.head == self.list.items.len) return self.reset();
                const rows = self.list.items;
                const len = self.count();
                if (self.retired == 0) {
                    @memmove(rows[0..len], rows[self.head..]);
                } else {
                    var dest: usize = 0;
                    for (rows[self.head..]) |handle| {
                        if (!table.contains(handle)) continue;
                        rows[dest] = handle;
                        dest += 1;
                    }
                    std.debug.assert(dest == len);
                }
                self.list.shrinkRetainingCapacity(len);
                self.head = 0;
                self.retired = 0;
            }
        };

        pub const Row = struct {
            generation: Generation,
            /// The next free row while this row sits in an owner's free chain.
            next_free: Index = none,
            value: ?V,
        };

        rows: std.ArrayList(Row) = .empty,
        /// An owner's free chain, most recently freed first, so a churning
        /// index space stays compact.
        free_head: Index = none,
        len: u32 = 0,

        pub const empty: Self = .{};

        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            self.rows.deinit(allocator);
            self.* = .{};
        }

        /// Live rows.
        pub fn count(self: *const Self) usize {
            return self.len;
        }

        /// Rows ever minted or reserved, live or free.
        pub fn rowCount(self: *const Self) usize {
            return self.rows.items.len;
        }

        /// The live row `handle` names, or null for a handle whose row was
        /// freed, was never minted, or was never placed here.
        pub fn get(self: *const Self, handle: H) ?V {
            const row = self.rowOf(handle) orelse return null;
            return row.value;
        }

        /// `get`, by address. The address holds until the next row is added.
        pub fn getPtr(self: *Self, handle: H) ?*V {
            const row = self.rowOf(handle) orelse return null;
            if (row.value == null) return null;
            return &row.value.?;
        }

        pub fn contains(self: *const Self, handle: H) bool {
            const row = self.rowOf(handle) orelse return false;
            return row.value != null;
        }

        /// Free the row `handle` names. True when it was live.
        pub fn remove(self: *Self, handle: H) bool {
            return self.fetchRemove(handle) != null;
        }

        /// Free the row `handle` names and hand back its value. An owner
        /// advances the row's generation and chains it for the next mint. A
        /// mirror keeps the generation, because the owner decides when the
        /// index is spent, and only clears the value.
        pub fn fetchRemove(self: *Self, handle: H) ?V {
            const row = self.rowOf(handle) orelse return null;
            const value = row.value orelse return null;
            row.value = null;
            self.len -= 1;
            if (role == .owner) {
                // Generation zero is the never-minted mark. A row that reaches
                // it has spent every generation, so it retires: it is never
                // chained for a mint again, and its handles all miss.
                row.generation +%= 1;
                if (row.generation == 0) return value;
                row.next_free = self.free_head;
                self.free_head = index(handle);
            }
            return value;
        }

        /// Walk every live value by address.
        pub fn valueIterator(self: *const Self) ValueIterator {
            return .{ .rows = self.rows.items };
        }

        /// Walk once from a saved row, wrapping at the end. Save the
        /// iterator's `at` after a value to resume past it even if that
        /// value or an earlier one is removed between walks.
        pub fn valueRanges(self: *const Self, start: usize) [2]ValueIterator {
            const rows = self.rows.items;
            const turn = @min(start, rows.len);
            return .{ .{ .rows = rows, .at = turn }, .{ .rows = rows[0..turn] } };
        }

        pub const ValueIterator = struct {
            rows: []Row,
            at: usize = 0,

            /// Intersect this walk with a subset reserved alongside the
            /// rows. The caller can remove the row just returned. Other
            /// changes to the set may wait until the next walk.
            pub fn marked(self: *ValueIterator, marks: std.bit_set.Dynamic) Marked {
                std.debug.assert(marks.bit_length >= self.rows.len);
                const width = @bitSizeOf(std.bit_set.Dynamic.MaskInt);
                const first = self.at / width;
                const base = first * width;
                // Borrow only the words overlapping this range. The first
                // and last words may also contain rows outside the range.
                const view: std.bit_set.Dynamic = .{
                    .masks = marks.masks + first,
                    .bit_length = self.rows.len - base,
                };
                return .{ .range = self, .base = base, .bits = view.iterator(.{}) };
            }

            pub const Marked = struct {
                range: *ValueIterator,
                base: usize,
                bits: std.bit_set.Dynamic.Iterator(.{}),

                pub fn next(self: *Marked) ?*V {
                    while (self.bits.next()) |bit| {
                        const i = self.base + bit;
                        if (i >= self.range.rows.len) return null;
                        if (i < self.range.at) continue;
                        self.range.at = i + 1;
                        if (self.range.rows[i].value) |*value| return value;
                    }
                    return null;
                }
            };

            pub fn next(self: *ValueIterator) ?*V {
                while (self.at < self.rows.len) {
                    const row = &self.rows[self.at];
                    self.at += 1;
                    if (row.value != null) return &row.value.?;
                }
                return null;
            }
        };

        /// Walk the handle of every live row. A walk may change what each row
        /// holds but must not grow the row array: neither `mint` nor a
        /// mirror's `reserve` may run inside it.
        pub fn handleIterator(self: *const Self) HandleIterator {
            return .{ .rows = self.rows.items };
        }

        pub const HandleIterator = struct {
            rows: []Row,
            at: usize = 0,

            pub fn next(self: *HandleIterator) ?H {
                while (self.at < self.rows.len) {
                    const at = self.at;
                    self.at += 1;
                    const row = &self.rows[at];
                    if (row.value != null) return build(H, @intCast(at), row.generation);
                }
                return null;
            }
        };

        /// Whether every index is spent, the precondition `mint` asserts.
        pub fn full(self: *const Self) bool {
            comptime std.debug.assert(role == .owner);
            return self.free_head == none and self.rows.items.len >= row_limit;
        }

        /// Mint a handle for `value` on the most recently freed row, or on a
        /// new one when none is free. The caller checked `full` first.
        pub fn mint(self: *Self, allocator: std.mem.Allocator, value: V) std.mem.Allocator.Error!H {
            comptime std.debug.assert(role == .owner);
            std.debug.assert(!self.full());
            if (self.free_head != none) {
                const at = self.free_head;
                const row = &self.rows.items[at];
                self.free_head = row.next_free;
                row.next_free = none;
                row.value = value;
                self.len += 1;
                return build(H, at, row.generation);
            }
            const at: Index = @intCast(self.rows.items.len);
            try self.rows.append(allocator, .{ .generation = 1, .value = value });
            self.len += 1;
            return build(H, at, 1);
        }

        /// Make room for the row `handle` names, so `placeReserved` cannot
        /// fail. Rows up to that index that hold nothing are added with
        /// generation zero, which no handle carries.
        pub fn reserve(self: *Self, allocator: std.mem.Allocator, handle: H) std.mem.Allocator.Error!void {
            return self.reserveWithMarks(allocator, handle, null);
        }

        /// Reserve every subset before publishing a row. A failed resize
        /// can grow storage but never exposes a row missing a bit.
        pub fn reserveWithMarks(self: *Self, allocator: std.mem.Allocator, handle: H, marks: ?*MarkPair) std.mem.Allocator.Error!void {
            comptime std.debug.assert(role == .mirror);
            const needed = @as(usize, index(handle)) + 1;
            try self.rows.ensureTotalCapacity(allocator, needed);
            if (marks) |pair| try pair.reserve(allocator, self.rows.capacity);
            while (self.rows.items.len < needed)
                self.rows.appendAssumeCapacity(.{ .generation = 0, .value = null });
        }

        /// Place `value` under `handle` on a row `reserve` made room for. A
        /// row still holding a value under an older generation is an
        /// internal invariant failure: the owner freed that handle and this
        /// mirror never followed.
        pub fn placeReserved(self: *Self, handle: H, value: V) void {
            comptime std.debug.assert(role == .mirror);
            const row = &self.rows.items[index(handle)];
            std.debug.assert(row.value == null);
            row.generation = generation(handle);
            row.value = value;
            self.len += 1;
        }

        /// Clear every value and keep the rows, so a later `reserve` for a
        /// handle already seen allocates nothing.
        pub fn clearRetainingCapacity(self: *Self) void {
            comptime std.debug.assert(role == .mirror);
            for (self.rows.items) |*row| row.value = null;
            self.len = 0;
        }

        fn rowOf(self: *const Self, handle: H) ?*Row {
            const at = index(handle);
            if (at >= self.rows.items.len) return null;
            const row = &self.rows.items[at];
            if (row.generation != generation(handle)) return null;
            return row;
        }
    };
}
