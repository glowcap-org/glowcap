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
const admission = @import("../host/admission.zig");
const host_mod = @import("../host.zig");
const sparse_index = @import("../sparse_index.zig");
const value_mod = @import("../value.zig");

const Host = host_mod.Host;

pub const Row = struct {
    origin: Origin,
    state: State = .pending,
    abandoned: bool = false,
    /// The last cycle search that read this row's data (`settled_data`), so
    /// one search reads it once however many values name it. It sits in the
    /// padding after `abandoned`.
    searched: u32 = 0,
    /// Intrusive links by id. Map growth can move the rows.
    previous: u64 = 0,
    next: u64 = 0,
    projections: std.ArrayList(Projection) = .empty,
    fifo: Fifo = .{},
    // Withdrawal keeps the survivors before write and the unread suffix
    // from read onward. The gap owns nothing, even during a callback.
    gap: struct { write: usize = 0, read: usize = 0 } = .{},

    const Fifo = engine.ActionFifo(PendingOperation);

    pub fn operationCount(self: *const Row) usize {
        return self.fifo.liveLen() - (self.gap.read - self.gap.write);
    }

    pub fn hasOperations(self: *const Row) bool {
        return self.operationCount() != 0;
    }

    /// A callback touching this queue ends the current scan. The next
    /// withdrawal will start over with the order the callback left behind.
    pub fn operations(self: *Row) *Fifo {
        if (self.gap.read != 0) {
            self.fifo.discardUnpopped(self.gap.write, self.gap.read - self.gap.write);
            self.gap = .{};
        }
        return &self.fifo;
    }

    pub fn takeOperations(self: *Row) Fifo {
        const queue = self.operations();
        const owned = queue.*;
        queue.* = .{};
        return owned;
    }

    pub fn transferQueue(self: *Row, host: *Host, to: *Row) void {
        const src = self.operations();
        const dst = to.operations();
        if (to.hasOperations()) {
            dst.list.appendSliceAssumeCapacity(src.unpopped());
            src.deinit(host.allocator);
            src.* = .{};
            return;
        }
        std.mem.swap(Fifo, src, dst);
    }

    pub fn advanceOperation(self: *Row, host: *Host, id: capability.PromiseId) void {
        _ = self.removeOperation(host, id, 0);
    }

    pub fn operationForVow(self: *Row, vow_id: u64) usize {
        return self.operations().indexOfUnique(vow_id, PendingOperation.resultVow) orelse unreachable;
    }

    pub fn removeOperation(self: *Row, host: *Host, id: capability.PromiseId, index: usize) PendingOperation {
        const queue = self.operations();
        const result = queue.removeUnpopped(index);
        host.promise_queues.remove(host.allocator, result.owner(), id);
        if (!self.hasOperations()) queue.trimDrained(host.allocator, sparse_index.steady_index_bytes);
        return result;
    }

    /// Retire plain tells together. Hand back at most one delivery that
    /// can invoke user code, after updating both the queue and its index.
    pub fn withdraw(self: *Row, host: *Host, id: capability.PromiseId, session: ?*host_mod.HostSession, count: usize) ?PendingOperation {
        const owner = if (session) |source| source.peer_handle else null;
        const live = self.fifo.unpoppedMut();
        var read = self.gap.read;
        var write = self.gap.write;
        var tells: usize = 0;
        var pending: ?PendingOperation = null;
        while (tells < count) {
            const op = &live[read];
            if (op.owner() != owner) {
                if (write != read) live[write] = op.*;
                write += 1;
                read += 1;
                continue;
            }
            read += 1;
            if (session == null or op.action != .tell or op.action.tell.retained_capabilities.len != 0) {
                pending = op.*;
                break;
            }
            op.deinit(host.allocator);
            tells += 1;
        }
        self.gap = .{ .read = read, .write = write };
        const removed = tells + @as(usize, @intFromBool(pending != null));
        host.promise_queues.removeMany(host.allocator, owner, id, removed);
        if (removed == count) {
            const queue = self.operations();
            if (!self.hasOperations()) queue.trimDrained(host.allocator, sparse_index.steady_index_bytes);
        }
        if (tells != 0) admission.finishSessionOperations(host, session.?, tells);
        return pending;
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
            /// What a row made for an answer that had already settled took
            /// from its session's `max_lifted_answer_bytes` for the row
            /// itself, returned when the row leaves. Zero for a row that
            /// subscribed to a pending answer, which `max_lifted_answers`
            /// counts.
            seat_charge: u32 = 0,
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
        stage: Stage = .queued,
        /// How many session finishes had begun on this Host when the
        /// operation queued. Only the settlement names the session it goes
        /// to, and that session refuses it when its own finish is one of them
        /// (`SessionFinishes.carries`).
        finishes_seen: u64,
        action: Action,

        // A queue moves its rows when one ahead of them leaves. At 128 bytes
        // the baseline x86-64 build copies a row in place, and a larger one
        // costs a library call for each row moved.
        comptime {
            std.debug.assert(@sizeOf(PendingOperation) <= 128);
        }

        pub const Stage = union(enum) {
            provisional: *@import("staging.zig").TurnQueue,
            queued,
            /// The session the delivery rides.
            dispatched: engine.PeerHandle,
            /// A local actor took the delivery.
            dispatched_local,

            /// Whether the operation is still in its queue, undelivered.
            pub fn waits(self: Stage) bool {
                return switch (self) {
                    .provisional, .queued => true,
                    .dispatched, .dispatched_local => false,
                };
            }
        };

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
                .dispatched_local => null,
            };
        }

        pub const Action = union(enum) {
            send: OwnedMessage,
            tell: OwnedMessage,
            listen,
        };

        pub const OwnedMessage = struct {
            /// An arena over the Host's allocator, which every queued
            /// message shares and so none stores.
            storage: std.heap.ArenaAllocator.State,
            verb: ?[]const u8,
            values: []const value_mod.Value,
            /// The arena owns the backing storage. Keep only the suffix
            /// whose Host retains still need to be released.
            retained_capabilities: []const capability.Ref,
        };

        pub fn retainedMessage(self: *PendingOperation) ?*OwnedMessage {
            return switch (self.action) {
                .send, .tell => |*message| if (message.retained_capabilities.len != 0) message else null,
                .listen => null,
            };
        }

        pub fn deinit(self: *PendingOperation, allocator: std.mem.Allocator) void {
            switch (self.action) {
                .send, .tell => |*message| {
                    std.debug.assert(message.retained_capabilities.len == 0);
                    message.storage.promote(allocator).deinit();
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
        /// The arena that holds `value` and `seat`, which grows no more once
        /// the data is owned. The Host's allocator is its child.
        storage: std.heap.ArenaAllocator.State,
        value: value_mod.Value,
        /// What a copy of an answer's data took from its origin session's
        /// `max_lifted_answer_bytes`, returned when the data is freed. Zero
        /// for a vow's data, which takes no charge.
        charge: u32 = 0,
        /// Where the data waits, once its row is retired, for a release
        /// already running to reach its capabilities (`release.zig`). It is
        /// allocated from `storage` with the data and holds nothing until then.
        seat: *Seat,

        pub const Seat = struct {
            next: ?*Seat,
            data: SettledData,
            origin_peer: ?engine.PeerHandle,
        };
    };

    pub const State = union(enum) {
        pending,
        /// The settled capability is lifted and held while projections and
        /// queued operations are still being finished, so a settle that
        /// waited for room resumes without lifting twice.
        settling: Host.CapabilityLift,
        /// The settled data is owned and held while projections and queued
        /// operations are still being finished.
        settling_data: SettledData,
        fulfilled: capability.Ref,
        /// Settled to data. A send to the promise breaks with the reason a
        /// message to a non-object gets, and a listen fulfills with the data.
        fulfilled_data: SettledData,
        /// The promise breaks with this reason, and the pump has yet to tell
        /// everyone: a vow fired where nothing may refuse, or a recipient of the
        /// break is full.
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
