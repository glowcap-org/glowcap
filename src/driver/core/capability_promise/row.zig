//! The state contract for one Host-owned capability promise: a signed give
//! redeemed inline, a partner's pending answer passed as an argument, or a
//! public Host vow passed as one (ADR-0068).
//!
//! `host.zig` stores these rows while `capability_promise.zig` drives their
//! lifecycle. Keeping the row vocabulary here makes that shared contract
//! explicit without making the Host storage owner depend on the lifecycle
//! implementation's private operations.

const std = @import("std");

const engine = @import("engine");
const model = @import("model");

const capability = @import("../capability.zig");
const host_mod = @import("../host.zig");
const sparse_index = @import("../sparse_index.zig");
const value_mod = @import("../value.zig");

const Host = host_mod.Host;

pub const Row = struct {
    origin: Origin,
    state: State = .pending,
    abandoned: bool = false,
    /// Intrusive links by id. Map growth can move the rows.
    previous: u64 = 0,
    next: u64 = 0,
    projections: std.ArrayList(Projection) = .empty,
    operations: engine.ActionFifo(PendingOperation) = .{},

    pub fn hasOperations(self: *const Row) bool {
        return self.operations.liveLen() != 0;
    }

    pub fn transferQueue(self: *Row, host: *Host, to: *Row) void {
        if (to.hasOperations()) {
            to.operations.list.appendSliceAssumeCapacity(self.operations.unpopped());
            self.operations.deinit(host.allocator);
            self.operations = .{};
            return;
        }
        std.mem.swap(@TypeOf(self.operations), &self.operations, &to.operations);
    }

    pub fn advanceOperation(self: *Row, host: *Host, id: capability.PromiseId) void {
        _ = self.removeOperation(host, id, 0);
    }

    pub fn removeOperation(self: *Row, host: *Host, id: capability.PromiseId, index: usize) PendingOperation {
        // A disconnect often withdraws a whole queue in order. Popping the
        // head avoids shifting the remaining messages after each withdrawal.
        const result = if (index == 0)
            self.operations.pop(host.allocator).?
        else
            self.operations.removeUnpopped(index);
        host.promise_queues.remove(host.allocator, result.owner(), id);
        if (!self.hasOperations()) {
            self.operations.trimDrained(host.allocator, sparse_index.steady_index_bytes);
        }
        return result;
    }

    /// A session tell with no retained capabilities owns only its arena.
    /// Compact surviving deliveries once, stopping before any operation
    /// whose retirement could reenter the Host and change this FIFO.
    pub fn withdrawTells(self: *Row, host: *Host, id: capability.PromiseId, source: *host_mod.HostSession, start: usize) bool {
        const live = self.operations.unpoppedMut();
        var read = start;
        var write = start;
        while (read < live.len) : (read += 1) {
            const op = &live[read];
            if (op.owner() != source.peer_handle) {
                // A departing prefix needs only a head advance. Sliding the
                // tail here could make alternating tells and calls quadratic.
                if (write == 0) break;
                live[write] = op.*;
                write += 1;
            } else if (op.action == .tell and op.action.tell.retained_capabilities.len == 0) {
                op.deinit();
            } else break;
        }
        const removed = read - write;
        if (removed == 0) return false;
        if (write == 0) {
            self.operations.head += removed;
            if (!self.hasOperations()) self.operations.trimDrained(host.allocator, sparse_index.steady_index_bytes);
        } else {
            @memmove(live[write .. live.len - removed], live[read..]);
            const list = &self.operations.list;
            list.shrinkRetainingCapacity(list.items.len - removed);
        }
        host.promise_queues.removeMany(host.allocator, source.peer_handle, id, removed);
        for (0..removed) |_| host.finishSessionOperation(source);
        return true;
    }

    /// What the promise stands for, and which session's close ends it.
    pub const Origin = union(enum) {
        /// The session whose signed give created this promise. Its session
        /// key is the recipient identity accepted by the exporter. Closing
        /// that session therefore ends redemption authority even when another
        /// session has already pipelined through this Host identity.
        inline_give: engine.PeerHandle,
        /// The session whose pending answer this promise stands for. The row
        /// holds one retain on the answer payload until the answer settles,
        /// so the stored resolution outlives the partner's GC of the position.
        answer: Answer,
        /// A public Host vow this Host asked, passed outbound as a
        /// capability. The vow row names this promise as its watcher and
        /// stages the settlement here when it fires. Closing the vow's
        /// session ends it, as it ends the vow. A vow for a send between
        /// two actors of this Host rides no session, and the Host owns its
        /// promise until the local answer settles it.
        vow: Vow,

        pub const Answer = struct {
            peer_handle: engine.PeerHandle,
            target: engine.AnswerTarget,
            /// The retained payload, or null once the row settled and gave
            /// the retain back. The payload's `host_promise` names this row
            /// while it is held, so the same answer lifts to one promise.
            payload: ?*engine.AnswerPayload,
        };

        pub const Vow = struct {
            /// Null when the vow rides no session.
            peer_handle: ?engine.PeerHandle,
            vow_id: u64,
            /// The seat reserved when the promise was made is spent: the fire
            /// published the `promise_settled` action on it, or the promise
            /// finished or was forgotten without one and gave it back.
            seat_spent: bool = false,
        };

        /// The session whose close ends this promise, or null for one the
        /// Host owns.
        pub fn peer(self: Origin) ?engine.PeerHandle {
            return switch (self) {
                .inline_give => |peer_handle| peer_handle,
                .answer => |answer| answer.peer_handle,
                .vow => |vow| vow.peer_handle,
            };
        }
    };

    pub const Projection = struct {
        peer_handle: engine.PeerHandle,
        export_position: model.ExportPosition,
        answer_target: engine.AnswerTarget,
    };

    pub const PendingOperation = struct {
        source: Source,
        stage: union(enum) {
            provisional: *@import("staging.zig").TurnQueue,
            queued,
            /// The session the delivery rides, or null for a local actor.
            dispatched: ?engine.PeerHandle,
        } = .queued,
        action: Action,

        /// Who queued the operation. A session is charged for it and hears
        /// its answer. A send with no session keeps the reply owner a direct
        /// send would have used.
        pub const Source = union(enum) {
            session: struct {
                peer: engine.PeerHandle,
                /// The vow minted for a send or a listen. A tell has none.
                vow: ?u64,
            },
            local: @import("../host/parked.zig").Parked,

            pub fn peer(self: Source) ?engine.PeerHandle {
                return switch (self) {
                    .session => |session| session.peer,
                    .local => null,
                };
            }
        };

        /// The Host vow that hears the answer and cancels the operation
        /// while it waits.
        pub fn resultVow(self: *const PendingOperation) ?u64 {
            return switch (self.source) {
                .session => |session| session.vow,
                .local => |parked| parked.resultVow(),
            };
        }

        /// The session whose close ends the operation: the one that queued
        /// it, or once its send or listen is out, the one that carries it.
        /// Null for one no session queued, which the Host ends.
        pub fn owner(self: *const PendingOperation) ?engine.PeerHandle {
            const source = self.source.peer() orelse return null;
            if (self.action == .tell) return source;
            return switch (self.stage) {
                .provisional, .queued => source,
                .dispatched => |carrier| carrier,
            };
        }

        pub const Action = union(enum) {
            send: OwnedMessage,
            tell: OwnedMessage,
            listen,
        };

        pub const OwnedMessage = struct {
            arena: std.heap.ArenaAllocator,
            verb: ?[]const u8,
            values: []const value_mod.Value,
            retained_capabilities: []capability.Ref,
            release_head: usize = 0,
        };

        pub fn deinit(self: *PendingOperation) void {
            switch (self.action) {
                .send, .tell => |*message| {
                    std.debug.assert(message.release_head == message.retained_capabilities.len);
                    message.arena.deinit();
                },
                .listen => {},
            }
            switch (self.source) {
                .session => {},
                .local => |parked| parked.producer.release(),
            }
        }
    };

    /// A resolution to data rather than to a capability. The value is owned
    /// by its arena, and every capability inside it holds a Host retain the
    /// row releases with the value.
    pub const SettledData = struct {
        arena: std.heap.ArenaAllocator,
        value: value_mod.Value,
    };

    pub const State = union(enum) {
        pending,
        /// The settled capability is lifted and held while projections and
        /// queued operations are still being finished, so a parked settle
        /// resumes without lifting twice.
        settling: Host.CapabilityLift,
        /// The settled data is owned and held while projections and queued
        /// operations are still being finished.
        settling_data: SettledData,
        fulfilled: capability.Ref,
        /// Settled to data. A send to the promise breaks with the reason a
        /// message to a non-object gets, and a listen fulfills with the data.
        fulfilled_data: SettledData,
        /// A vow broke and the break is held until the pump breaks the
        /// promise, since the vow fires where nothing may refuse.
        breaking: Failure,
        broken: Failure,

        /// Whether the promise still accepts queued operations and routes
        /// through its origin session: it is unsettled, or settled and still
        /// finishing what was queued. A held break accepts nothing more.
        pub fn isPending(self: State) bool {
            return switch (self) {
                .pending, .settling, .settling_data => true,
                .breaking, .fulfilled, .fulfilled_data, .broken => false,
            };
        }

        /// Whether a settlement is still owed to the promise's holders and
        /// projections: everything short of a settled row.
        pub fn awaitsSettlement(self: State) bool {
            return switch (self) {
                .pending, .settling, .settling_data, .breaking => true,
                .fulfilled, .fulfilled_data, .broken => false,
            };
        }
    };

    pub const Failure = @import("../host/failure_text.zig");
};
