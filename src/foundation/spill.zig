//! The unconsumed bytes of one inbound stream.
//!
//! A CapTP stream arrives in chunks that do not line up with frame boundaries,
//! so at any moment a reader may hold the front of a frame whose rest has not
//! arrived. Those bytes have to wait somewhere contiguous, because the one
//! parser decodes a prefix and needs it whole. That waiting room is a `Spill`.
//!
//! It lives in `foundation` because every tier that reads a stream needs one and
//! the tiers cannot reach each other: `net` folds a parser over a live byte
//! stream, while `driver_core` is byte-fed and imports no transport at all.
//! Each would otherwise keep its own copy of this buffer, and the two would
//! drift. This is the one copy, and being bytes and nothing else (no reader, no codec, no
//! session) is what lets both tiers share it.
//!
//! What it costs is named in ADR-0012: the steady state is inactive and
//! allocation-free, and a frame that straddles a boundary pays one bounded copy
//! into the spill. The blocking and byte-fed readers share one prefix
//! scanner. Each takes only the bytes that complete the current frame.

const std = @import("std");

/// A contiguous, growable holding area for stream bytes that have arrived but
/// not yet been consumed as a whole frame.
///
/// The lifecycle is: `absorbBytes` the front of a frame that could not be
/// consumed, read the waiting prefix back with `bytes`, and `consume` it once
/// the frame completes. `isActive` says bytes wait. A reader leaves
/// subsequent frames in its input buffer. A host tail also holds whole frames
/// behind a paused dispatch.
///
/// Boundedness is not this type's to enforce. It grows to hold what it is
/// given, and the caller bounds that: the envelope's declared length is
/// checked against `max_frame_bytes` before its body is allowed to accumulate
/// (ADR-0012), so a prefix that is still incomplete is under the cap.
pub const Spill = struct {
    buf: []u8 = &.{},
    /// Where the waiting bytes start in `buf`. A consume steps past its bytes
    /// here, and the next reservation that needs the room moves the waiting
    /// bytes back to the front. The offset and the length share one word, so
    /// a spill holds at most `max_bytes`.
    head: u32 = 0,
    len: u32 = 0,

    /// The most bytes one spill holds. A reservation past it is refused as
    /// `OutOfMemory`, the same refusal as one past the caller's own limit.
    pub const max_bytes: usize = std.math.maxInt(u32);

    /// Whether bytes are waiting here. While active, the spill, not the
    /// caller's own buffer, is the prefix the one parser decodes.
    pub fn isActive(self: *const Spill) bool {
        return self.len > 0;
    }

    /// The contiguous waiting prefix.
    pub fn bytes(self: *const Spill) []const u8 {
        return self.buf[self.head..][0..self.len];
    }

    /// Whether `incoming_len` more bytes fit behind the waiting ones, after
    /// moving them to the front when a consumed prefix holds the room. One
    /// move per reservation, never per consume.
    fn fits(self: *Spill, incoming_len: usize, needed: usize) bool {
        if (incoming_len <= self.buf.len - self.head - self.len) return true;
        if (self.head == 0) return false;
        if (needed > self.buf.len) return false;
        @memmove(self.buf[0..self.len], self.buf[self.head..][0..self.len]);
        self.head = 0;
        return true;
    }

    /// Copy `incoming` onto the end of what is waiting. `incoming` is borrowed
    /// for the call, so a caller may hand over a recycled pool buffer or a
    /// transient chunk. Grows geometrically. The caller's own cap check is what
    /// bounds the growth.
    pub fn absorbBytes(self: *Spill, allocator: std.mem.Allocator, incoming: []const u8) std.mem.Allocator.Error!void {
        if (incoming.len == 0) return;
        try self.ensureUnusedCapacityBounded(allocator, incoming.len, std.math.maxInt(usize));
        self.absorbBytesAssumeCapacity(incoming);
    }

    /// Reserve space for an admitted fragment. Grow with the bytes received,
    /// never past the end of the unit. An old allocation may already be larger
    /// (a parked suffix can contain several units). No bytes are committed.
    pub fn ensureUnusedCapacityBounded(self: *Spill, allocator: std.mem.Allocator, incoming_len: usize, limit: usize) std.mem.Allocator.Error!void {
        const needed = std.math.add(usize, self.len, incoming_len) catch return error.OutOfMemory;
        if (self.fits(incoming_len, needed)) return;
        const bound = @min(limit, max_bytes);
        if (needed > bound) return error.OutOfMemory;
        // No fixed floor: a byte-fed Host often holds just a handful of
        // bytes, while the stream reader arrives with a full read buffer.
        const geometric = @max(self.buf.len *| 2, needed);
        try self.grow(allocator, @min(geometric, bound));
    }

    /// The exact-growth sibling for a caller whose retained bytes are a hard
    /// per-connection budget. Exact growth keeps allocator capacity from
    /// silently exceeding the logical ceiling through geometric doubling.
    pub fn absorbBytesPrecise(self: *Spill, allocator: std.mem.Allocator, incoming: []const u8) std.mem.Allocator.Error!void {
        if (incoming.len == 0) return;
        try self.ensureUnusedCapacityPrecise(allocator, incoming.len);
        self.absorbBytesAssumeCapacity(incoming);
    }

    /// Reserve exact room for one borrowed append without committing any of
    /// its bytes. A caller with another fallible preflight can reserve both
    /// resources first, then use `absorbBytesAssumeCapacity` as one atomic
    /// ownership transfer.
    pub fn ensureUnusedCapacityPrecise(self: *Spill, allocator: std.mem.Allocator, incoming_len: usize) std.mem.Allocator.Error!void {
        const needed = std.math.add(usize, self.len, incoming_len) catch return error.OutOfMemory;
        if (self.fits(incoming_len, needed)) return;
        if (needed > max_bytes) return error.OutOfMemory;
        try self.grow(allocator, needed);
    }

    /// Replace the buffer with one of `capacity` bytes, the waiting bytes at
    /// its front.
    fn grow(self: *Spill, allocator: std.mem.Allocator, capacity: usize) std.mem.Allocator.Error!void {
        if (self.head == 0) {
            self.buf = try allocator.realloc(self.buf, capacity);
            return;
        }
        const grown = try allocator.alloc(u8, capacity);
        @memcpy(grown[0..self.len], self.bytes());
        allocator.free(self.buf);
        self.buf = grown;
        self.head = 0;
    }

    /// Commit bytes after reserving capacity.
    pub fn absorbBytesAssumeCapacity(self: *Spill, incoming: []const u8) void {
        const end = @as(usize, self.head) + self.len;
        std.debug.assert(incoming.len <= self.buf.len - end);
        @memcpy(self.buf[end..][0..incoming.len], incoming);
        self.len += @intCast(incoming.len);
    }

    /// Drop the bytes absorbed after a mark: the spill keeps its first `len`
    /// bytes and its buffer. A caller whose later step is refused rolls back to
    /// the length it recorded before absorbing.
    pub fn truncate(self: *Spill, len: usize) void {
        std.debug.assert(len <= self.len);
        self.len = @intCast(len);
    }

    /// Drop `n` consumed bytes (one decoded frame) off the front. Leftover
    /// bytes (the start of the next frame) stay where they are and keep the
    /// spill active, so draining many parked frames one at a time reads each
    /// byte once.
    ///
    /// `retain` is how much capacity a fully drained spill keeps, and it is the
    /// one place the tiers legitimately differ. The connection loop passes `0`,
    /// so its drained spill holds no memory and the next straddling frame pays
    /// a fresh allocation. The byte-fed Host tail names a steady size
    /// and keeps that much, and only a burst above it is returned. Passing the
    /// wrong one is a footprint decision, not a correctness one, which is why it
    /// is a per-call number rather than a field every connection would carry.
    pub fn consume(self: *Spill, allocator: std.mem.Allocator, n: usize, retain: usize) void {
        std.debug.assert(n <= self.len);
        if (n < self.len) {
            self.head += @intCast(n);
            self.len -= @intCast(n);
            return;
        }
        self.head = 0;
        self.len = 0;
        if (self.buf.len <= retain) return;
        if (retain != 0 and allocator.resize(self.buf, retain)) {
            self.buf = self.buf[0..retain];
            return;
        }
        // Nothing is live. Avoid copying consumed bytes into a replacement
        // or holding the burst while asking for a smaller allocation.
        allocator.free(self.buf);
        self.buf = if (retain == 0) &.{} else allocator.alloc(u8, retain) catch &.{};
    }

    /// Give back the capacity behind the waiting bytes. A drained spill
    /// keeps none. One that still holds bytes keeps its buffer when the
    /// allocator cannot shrink it in place.
    pub fn releaseUnused(self: *Spill, allocator: std.mem.Allocator) void {
        if (self.len == 0) return self.consume(allocator, 0, 0);
        if (self.head != 0) {
            @memmove(self.buf[0..self.len], self.bytes());
            self.head = 0;
        }
        if (self.buf.len > self.len and allocator.resize(self.buf, self.len)) self.buf = self.buf[0..self.len];
    }

    pub fn deinit(self: *Spill, allocator: std.mem.Allocator) void {
        allocator.free(self.buf);
        self.* = .{};
    }
};
