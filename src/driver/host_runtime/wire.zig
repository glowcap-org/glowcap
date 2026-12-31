//! Runtime-owned transport binding state: the owned storage and stable
//! identities that must move together through close and release. The
//! HostRuntime orchestrates these rows. They carry no I/O or lifecycle policy.

const std = @import("std");

const foundation = @import("foundation");
const model = @import("model");
const driver_core = @import("driver_core");
const OperationFailure = @import("../operation_failure.zig").OperationFailure;

/// A session wrapper dropped from inside a behavior callback transfers its
/// release request through this intrusive node. The wrapper owns the node, so
/// deferral adds no allocation and keeps the runtime lease alive.
pub const DeferredSessionRelease = struct {
    session: *driver_core.HostSession,
    ctx: *anyopaque,
    complete: *const fn (ctx: *anyopaque) bool,
    next: ?*DeferredSessionRelease = null,
    queued: bool = false,
};

/// One session's transport binding, retained after transport close until the
/// application releases its session handle.
pub const Wire = struct {
    link: Link,
    session: *driver_core.HostSession,
    /// The transport reported closure (EOF or fault). The wire stays owned so
    /// a view holding it observes closed state rather than a dangling row.
    closed: bool = false,
    /// Physical carrier retirement is a separate barrier from logical CapTP
    /// closure. Its progress arrives through the resident's readiness row.
    carrier_closed: bool = false,
    /// The resident accepted the complete terminal pressure frame.
    drain_after_abort: bool = false,
    /// When this wire's close ends whether or not it finished. Armed once: at
    /// the end of the partner's stream when the Host still has work to run for
    /// the session (`pump.finishAtEndOfStream`), when memory holds back an
    /// ended session's CLOSE (`carrier.boundRetainedCloses`), or else when the
    /// wire closes.
    carrier_close_deadline_ms: ?i64 = null,
    /// The logical primary plus the first carrier-cleanup consequence. Static
    /// names keep this bounded and allocation-free on the close path.
    close_failure: ?OperationFailure = null,
    /// A consumed session may transfer only its carrier into Runtime-owned
    /// retirement. Intrusive links make completion O(1) and allocation-free.
    /// `session` is never dereferenced while detached.
    detached: bool = false,
    retiring_prev: ?*Wire = null,
    retiring_next: ?*Wire = null,
    /// One owning session handle claimed release authority for this wire.
    session_handle_claimed: bool = false,
    /// Whether inbound application frames may dispatch. While unattended, the
    /// link parks the resident's pushed records in its bounded buffer.
    attended: bool = true,
    /// When the sweep next moves input memory held back
    /// (`held_input.holdForMemory`). Null while the wire waits for none.
    memory_retry_due_ms: ?i64 = null,
    /// Links into the runtime's `HeldWires`, set only while the wire is listed.
    held_prev: ?*Wire = null,
    held_next: ?*Wire = null,

    pub fn carrierClosed(self: *const Wire) bool {
        return self.carrier_closed;
    }

    /// `Link.park`, with the session told what the wire now holds for it.
    pub fn park(wire: *Wire, allocator: std.mem.Allocator, chunk: []const u8) (std.mem.Allocator.Error || error{ConnectionLost})!void {
        defer wire.chargeInput();
        return wire.link.park(allocator, wire.session.wire.framing, chunk);
    }

    /// `Link.adoptChunk`, with the session told what the wire now holds.
    pub fn adoptChunk(wire: *Wire, allocator: std.mem.Allocator, buffer: []u8, len: usize) void {
        wire.link.adoptChunk(allocator, wire.session.wire.framing, buffer, len);
        wire.chargeInput();
    }

    /// `Link.dropParked`, with the session told what the wire now holds.
    pub fn dropParked(wire: *Wire, allocator: std.mem.Allocator, bytes: usize) void {
        wire.link.dropParked(allocator, bytes);
        wire.chargeInput();
    }

    /// A frame and its memory charge leave together. The close verdict
    /// still needs to know whether the resident took the whole frame.
    pub fn finishPending(wire: *Wire, result: enum { sent, discarded }) void {
        wire.link.output.pending.frame.deinit();
        wire.session.transport_held_bytes = 0;
        wire.link.output = switch (result) {
            .sent => .idle,
            .discarded => .discarded,
        };
    }

    /// Include parked input in the memory session release would return.
    fn chargeInput(wire: *Wire) void {
        wire.session.transport_input_bytes = std.math.lossyCast(u32, wire.link.parked.capacity);
    }

    /// The wire's connection on its resident, with the outbound frame the
    /// resident's window refused and the inbound records parked while the
    /// session is unattended.
    pub const Link = struct {
        index: usize,
        conn: usize,
        output: Output = .idle,
        /// Inbound held while the session is unattended, and on an attended
        /// wire the one chunk its session refused for memory. A byte-stream wire
        /// holds the bytes as they arrived. A message-framed wire holds each
        /// packet behind its length, so `parkedPackets` hands back the same
        /// packets in order.
        parked: std.ArrayList(u8) = .empty,
        /// The read loop stopped with input left in the resident. It stops at
        /// the chunk that opened the session, so the embedder's post-open
        /// setup runs before later chunks dispatch, and before a read the
        /// session cannot take yet (`holdRead`). `resumeFeedTails` finishes
        /// the read.
        read_deferred: bool = false,
        /// The resident reported the partner's departure with a readable
        /// record: its buffered bytes stay readable, and the read that
        /// reaches the end closes the wire. A read that answers would-block
        /// is that end. The runtime counts on no further event from the
        /// connection after the closed edge, so a wire still pressured after
        /// its queue is offered once more closes instead of holding input
        /// (`heldForPressure`).
        resident_closed: bool = false,

        pub const Output = union(enum) {
            idle,
            pending: PendingOut,
            /// The resident lost a write after it took the whole frame.
            lost,
            /// The wire had a frame left to send when it stopped writing.
            discarded,

            pub fn failed(output: *const Output) bool {
                return output.* == .lost or output.* == .discarded;
            }

            pub fn unwritten(output: *const Output) bool {
                return output.* == .pending or output.* == .discarded;
            }
        };

        pub const PendingOut = struct {
            frame: foundation.Frame,
            prefix: [foundation.stream_framing.prefix_buffer_bytes]u8,
            prefix_len: usize,
            offset: usize,
        };

        const ParkedLength = u32;
        const parked_length_bytes = @sizeOf(ParkedLength);
        /// What a read buffer holds besides the largest read, so the buffer
        /// itself can become `parked` (`adoptChunk`).
        pub const read_overhead_bytes = parked_length_bytes;

        comptime {
            std.debug.assert(unattended_parked_cap_bytes <= std.math.maxInt(ParkedLength));
        }

        /// Hold `chunk` until the session is attended. A chunk that would
        /// take the buffer past `unattended_parked_cap_bytes` parks nothing
        /// and is refused as a lost connection. A packet's length counts
        /// against the cap, so the cap bounds the heap however small the
        /// packets are.
        pub fn park(
            link: *Link,
            allocator: std.mem.Allocator,
            framing: model.transport.WireFraming,
            chunk: []const u8,
        ) (std.mem.Allocator.Error || error{ConnectionLost})!void {
            const prefix = chunkOffset(framing);
            if (link.parked.items.len + prefix + chunk.len > unattended_parked_cap_bytes) return error.ConnectionLost;
            try link.parked.ensureUnusedCapacity(allocator, prefix + chunk.len);
            if (prefix != 0) {
                var length: [parked_length_bytes]u8 = undefined;
                std.mem.writeInt(ParkedLength, &length, @intCast(chunk.len), .little);
                link.parked.appendSliceAssumeCapacity(&length);
            }
            link.parked.appendSliceAssumeCapacity(chunk);
        }

        /// Where a read lands in its buffer, behind room for the length a
        /// parked packet keeps.
        pub fn chunkOffset(framing: model.transport.WireFraming) usize {
            return switch (framing) {
                .byte_stream => 0,
                .message => parked_length_bytes,
            };
        }

        /// Park the `len` bytes read into `buffer` (`chunkOffset`) behind what
        /// is parked, by keeping `buffer` itself. This is how a wire holds a
        /// chunk memory refused, so it needs no allocation. `buffer` came from
        /// `allocator` and holds every parked byte with room to spare. A
        /// buffer left more than half empty is traded for one of the bytes
        /// held when memory allows, so many held wires do not take the room
        /// the next read needs.
        pub fn adoptChunk(
            link: *Link,
            allocator: std.mem.Allocator,
            framing: model.transport.WireFraming,
            buffer: []u8,
            len: usize,
        ) void {
            const offset = chunkOffset(framing);
            const held = link.parked.items.len;
            const total = held + offset + len;
            @memmove(buffer[held + offset ..][0..len], buffer[offset..][0..len]);
            if (offset != 0) std.mem.writeInt(ParkedLength, buffer[held..][0..parked_length_bytes], @intCast(len), .little);
            @memcpy(buffer[0..held], link.parked.items);
            link.parked.deinit(allocator);
            link.parked = .fromOwnedSlice(buffer);
            if (total > buffer.len / 2) return link.parked.shrinkRetainingCapacity(total);
            link.parked.shrinkAndFree(allocator, total);
        }

        /// The packets a message-framed wire parked, oldest first. Each
        /// borrows the parked buffer.
        pub fn parkedPackets(link: *const Link) ParkedPackets {
            return .{ .rest = link.parked.items };
        }

        /// Remove the first `bytes` of the parked input, which the core took.
        /// An emptied buffer returns its capacity.
        pub fn dropParked(link: *Link, allocator: std.mem.Allocator, bytes: usize) void {
            std.debug.assert(bytes <= link.parked.items.len);
            const rest = link.parked.items.len - bytes;
            if (rest == 0) return link.parked.clearAndFree(allocator);
            @memmove(link.parked.items[0..rest], link.parked.items[bytes..]);
            link.parked.shrinkRetainingCapacity(rest);
        }

        pub const ParkedPackets = struct {
            rest: []const u8,

            pub fn next(self: *ParkedPackets) ?[]const u8 {
                if (self.rest.len == 0) return null;
                const length = std.mem.readInt(ParkedLength, self.rest[0..parked_length_bytes], .little);
                const packet = self.rest[parked_length_bytes..][0..length];
                self.rest = self.rest[parked_length_bytes + length ..];
                return packet;
            }
        };
    };
};

/// The wires the sweep visits: those holding a deferred read, parked bytes, or
/// input the core can resume that can move (`held_input.listable`), and a wire
/// that waits for memory (`held_input.holdForMemory`).
/// Wires link through each wire's own `held_prev` and `held_next`, so listing
/// allocates nothing. The list holds the newest
/// listing first, and the walk's order is no contract any caller relies on.
pub const HeldWires = struct {
    first: ?*Wire = null,
    /// The walk's position: the wire it visits next, and the wire whose visit
    /// is running until `remove` unlinks it. `remove` keeps both true.
    walk_next: ?*Wire = null,
    visiting: ?*Wire = null,
    walking: bool = false,

    pub fn contains(self: *const HeldWires, wire: *const Wire) bool {
        return wire.held_prev != null or self.first == wire;
    }

    /// List `wire` at the front. A listed wire keeps its place.
    pub fn add(self: *HeldWires, wire: *Wire) void {
        if (self.contains(wire)) return;
        wire.held_next = self.first;
        if (self.first) |first| first.held_prev = wire;
        self.first = wire;
    }

    /// Unlink `wire`. An unlisted wire is left as it is. A walk in progress
    /// moves past it.
    pub fn remove(self: *HeldWires, wire: *Wire) void {
        if (!self.contains(wire)) return;
        if (self.walk_next == wire) self.walk_next = wire.held_next;
        if (self.visiting == wire) self.visiting = null;
        if (wire.held_prev) |previous|
            previous.held_next = wire.held_next
        else
            self.first = wire.held_next;
        if (wire.held_next) |next| next.held_prev = wire.held_prev;
        wire.held_prev = null;
        wire.held_next = null;
    }

    /// Visit each listed wire once, front to back, and answer whether any
    /// visit acted. `sweep.visit(wire)` answers whether it acted, and
    /// `sweep.keeps(wire)` whether a wire still listed after its visit stays.
    /// A visit may unlink any wire through `remove`, its own included, and
    /// free what it unlinked: the walk goes on to the next listed wire. A
    /// wire a visit lists enters at the front, where the next walk finds it.
    /// One walk runs at a time. An error from a visit or a keep ends the walk
    /// and leaves the wires after that one listed.
    pub fn walk(self: *HeldWires, sweep: anytype) !bool {
        std.debug.assert(!self.walking);
        self.walking = true;
        defer {
            self.walking = false;
            self.walk_next = null;
            self.visiting = null;
        }
        var acted = false;
        self.walk_next = self.first;
        while (self.walk_next) |wire| {
            self.walk_next = wire.held_next;
            self.visiting = wire;
            if (try sweep.visit(wire)) acted = true;
            const visited = self.visiting orelse continue;
            self.visiting = null;
            if (!try sweep.keeps(visited)) self.remove(visited);
        }
        return acted;
    }
};

/// The most a wire may park before the embedder attends the session, counting
/// the length kept with each message packet. A peer that exceeds it is closed
/// instead of growing unclaimed heap.
pub const unattended_parked_cap_bytes: usize = 64 * 1024;
