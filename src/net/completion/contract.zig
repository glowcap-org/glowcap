//! Fixed completion-backend contract shared by the loop and its adapters:
//! namespace composition, operation results, and ready-queue mechanics. The
//! loop owns connection orchestration. Platform and transport adapters own how
//! operations reach this contract.
//!
//! ## Backend interface
//!
//! A backend is a struct providing the platform completion primitive. The loop
//! calls only these. Nothing in the loop issues a syscall directly:
//!
//!   * `Fd`: the platform socket handle type.
//!   * `init(allocator, queue_entries, read_buffers, read_buffer_bytes)`: build
//!     the backend. It owns a shared pool of `read_buffers` buffers with
//!     `read_buffer_bytes` bytes each.
//!   * `deinit(self)`: release the backend.
//!   * `ListenTarget`: the backend-owned listen target, the listening
//!     counterpart of `ConnectTarget`. A platform backend's is the port it
//!     binds on its construction-time interface. An adapter's wraps its
//!     platform's beside the adapter's own listener.
//!   * `loopListenTarget(port)`: the listener `completion.Loop`'s `listen`
//!     option opens, either the platform listener on `port` or a transport's
//!     own acceptor where it has no port.
//!   * `openListener(self, target)`: bind and listen for TCP, or arm a
//!     userspace transport acceptor.
//!   * `listenerPending(self, fd)`: whether the listener on `fd` still finishes
//!     a setup after `openListener` returned. A backend whose listeners are
//!     live at once answers false.
//!   * `ConnectTarget`: the backend-owned dial target. No shared union lets one
//!     backend receive another's target.
//!   * `startDial(self, user_data, target)`: own the whole start and report
//!     terminal success as result zero. The returned handle belongs to the loop
//!     slot before the completion arrives.
//!   * `ListenerAddress`: the backend-owned address a listener reports.
//!   * `listenerAddress(self, fd)`: the address of the listener on `fd`.
//!   * `listenerPort(address)`: the port of an address, or null when it has none.
//!   * `closeFd(self, fd)`: close a handle directly.
//!   * `closeCompletesArmed(self, fd)`: whether operations still armed on `fd`
//!     complete after `closeFd(fd)`. True only where an operation holds the
//!     handle past the descriptor's close. False where they go with it and
//!     complete nowhere.
//!   * `submitAccept(self, user_data, listen_fd)`: success reports the accepted
//!     handle in `Completion.accepted_fd`, or in `result` for an ordinary
//!     non-negative OS handle. Failure reports a negative result and no handle.
//!   * `submitRecv(self, user_data, fd)`: the backend selects a shared-pool
//!     buffer and lends it through `Completion.borrowed`. Pool pressure reports
//!     `recv_no_buffer` rather than a connection failure. A refused lazy buffer
//!     allocation completes the receive once with a negative result,
//!     `error.OutOfMemory`, no borrow, and no `recv_no_buffer`, because a refused
//!     acquisition creates no lease whose recycle could wake the read.
//!   * `submitSend(self, user_data, fd, bytes)`: send `bytes` on `fd`.
//!   * `submitCancel(self, cancel_user_data, target_user_data, fd)`: cancel the
//!     exact submitted recv without closing its handle. The target and
//!     cancellation completions may arrive in either order.
//!   * `submitClose(self, user_data, fd)`: close a listener, or close a
//!     connection after the loop calls `shutdownFd`. A listener's armed accept
//!     completes with result -1 and no failure, then the close completes with
//!     0, on every platform backend. A loop treats both as the end of the
//!     accept and never counts that result as an accept failure. A
//!     userspace backend whose shutdown is a no-op must synthesize completions
//!     for every pending recv and send. A close result releases the handle
//!     whatever its sign: the loop records a negative one as the connection's
//!     close failure and never retries it.
//!   * `shutdownFd(self, fd)`: shut a connection down ahead of its close.
//!   * Optional `finishWrites(self, fd) bool`: end a TCP connection's
//!     write direction after its last send, preserving the existing receive.
//!     True means SHUT_WR succeeded. False means unsupported or refused, with
//!     ownership and armed operations unchanged. Transport adapters reject
//!     their logical handles rather than shutting down an underlying carrier.
//!   * `wireFraming(self, fd)`: whether recv completions are arbitrary
//!     byte-stream chunks or complete message packets for this connection.
//!   * `recycleBorrowed(self, completion)`: release the exact receive buffer or
//!     cold-path failure record after the loop has consumed it.
//!   * `poll(self, out, timeout_ms)`: flush submissions and wait in the
//!     backend's own queue. A timeout or explicit wake with no completions
//!     returns zero. The resident parks the runtime here.
//!   * `peek(self, out)`: reap what the kernel already completed and submit
//!     nothing, so a caller that batches its submissions for one later `flush`
//!     can still turn completions into state between its verbs.
//!
//! Every backend also provides one readiness verb for descriptors it does not
//! own. Adapters run I/O through it (`net/transport/external/completion.zig`),
//! and the completion resident arms it on the runtime's other wake descriptors
//! as each park begins. The loop never calls it:
//!
//!   * `submitPoll(self, user_data, fd, interest)`: complete once with a
//!     non-negative result when `fd` is readable or writable, or has failed or
//!     hung up, consuming nothing. It is one-shot and occupies that direction of
//!     `fd` like a recv or send, so on the readiness backends (epoll, kqueue) a
//!     second operation in a direction already held returns
//!     `error.DescriptorBusy` before any state changes, `connect(2)` included.
//!     The io_uring backend keeps no table of ring operations, so it refuses
//!     only a second accept or `Interest.listener` poll on one descriptor, and
//!     a caller never relies on it to refuse a second recv, send, or poll. A caller
//!     cancels a poll (`submitCancel`) or closes through `submitClose` before
//!     `closeFd` or any other close of the descriptor: a close that bypasses
//!     the backend leaves the poll unsettled, and a backend that tracks the
//!     descriptor by number answers the next operation on a reused number with
//!     `DescriptorBusy`. `submitCancel` retires a poll, and it never closes
//!     `fd`. A descriptor that is a listening socket polls with
//!     `Interest.listener`.
//!     If memory runs out before registration, return `error.OutOfMemory`.
//!     Epoll reports its per-user watch limit as `error.EpollWatchLimit`.
//!     Either error lets the completion resident decline an optional park.
//!     An adapter that needs the poll receives the error. Other poll failures
//!     remain failures for both callers.
//!
//! A `submit*` refusal must mint no completion for that `user_data`. The loop
//! counts an operation only after successful submission. Violating this rule
//! can retire an idle seat and free storage still borrowed by the backend.
//! Conversely, every admitted operation must eventually produce exactly one
//! completion, including operations pending when `submitClose` is accepted.
//!
//! The loop separately accepts a `DialResolver` that maps OCapN locator parts
//! to `Backend.ConnectTarget`. That grammar belongs to the netlayer, never the
//! platform backend. A readiness backend may implement the contract by recording
//! submissions and performing I/O from `poll`. The loop observes the same
//! ownership and completion rules either way.

const std = @import("std");

const foundation = @import("foundation");
const engine = @import("engine");
const carrier_failure = @import("../carrier_failure.zig");

/// Why a connection is tearing down (ADR-0030).
pub const CloseReason = enum {
    ordinary,
    park_kill,
    drain_kill,
};

/// Complete teardown evidence captured before the loop releases the peer.
pub const CloseReport = struct {
    opened: bool,
    reason: CloseReason,
    failure: ?engine.AbortInfo,
};

/// One collision-free namespace layer for a completion-backend adapter.
///
/// Adapters share connection handles, completion `user_data`, and receive
/// buffer tokens with the backend they wrap. Ad-hoc sentinel ranges do not
/// compose: two wrappers can claim the same high bit and consume each other's
/// events. A wrapped backend therefore publishes `adapter_depth`. This type
/// derives the next disjoint layer for all three channels from that one fact.
///
/// Platform backends start at depth zero. Synthetic fds use successively
/// longer negative prefixes (`10`, `110`, ...), while user data and recv tokens
/// claim one high bit per layer. OS fds stay non-negative and Loop user data
/// stays below bit 35 (`max_conns <= maxInt(u32)`), so neither can collide.
pub fn AdapterNamespace(comptime Platform: type) type {
    if (!@hasDecl(Platform, "adapter_depth"))
        @compileError(@typeName(Platform) ++ " must declare `pub const adapter_depth = 0` before it can be wrapped by a completion adapter");
    if (Platform.Fd != i32)
        @compileError("completion adapter namespaces currently require a signed 32-bit Fd");

    const child_depth: u6 = Platform.adapter_depth;
    if (child_depth >= 30)
        @compileError("completion adapter namespace depth exhausted");

    return struct {
        const Namespace = @This();

        pub const depth: u6 = child_depth + 1;

        const fd_prefix_bits: u6 = child_depth + 2;
        const fd_id_bits: u6 = 32 - fd_prefix_bits;
        const fd_id_mask: u32 = (@as(u32, 1) << @intCast(fd_id_bits)) - 1;
        const fd_prefix: u32 = (~@as(u32, 0)) << @intCast(32 - (child_depth + 1));
        const fd_prefix_mask: u32 = (~@as(u32, 0)) << @intCast(32 - fd_prefix_bits);
        const user_data_bit: u64 = @as(u64, 1) << @intCast(63 - child_depth);
        const borrow_token_bit: u32 = @as(u32, 1) << @intCast(31 - child_depth);
        pub const max_fd_id: u32 = fd_id_mask;

        pub fn fdFromId(id: u32) error{AdapterHandleExhausted}!i32 {
            if (id > fd_id_mask) return error.AdapterHandleExhausted;
            return @bitCast(fd_prefix | id);
        }

        /// Compile-time counterpart for mechanically bounded sentinel handles.
        pub fn fdFromComptimeId(comptime id: u32) i32 {
            if (id > fd_id_mask) @compileError("completion adapter handle exceeds its namespace");
            return @bitCast(fd_prefix | id);
        }

        pub fn ownsFd(fd: i32) bool {
            const bits: u32 = @bitCast(fd);
            return bits & fd_prefix_mask == fd_prefix;
        }

        pub fn fdId(fd: i32) u32 {
            std.debug.assert(ownsFd(fd));
            return @as(u32, @bitCast(fd)) & fd_id_mask;
        }

        pub fn userData(payload: u64) u64 {
            std.debug.assert(payload & user_data_bit == 0);
            return payload | user_data_bit;
        }

        pub fn ownsUserData(value: u64) bool {
            return value & user_data_bit != 0;
        }

        pub fn userDataPayload(value: u64) u64 {
            std.debug.assert(ownsUserData(value));
            return value & ~user_data_bit;
        }

        pub fn borrowToken(token: u32) u32 {
            std.debug.assert(token & borrow_token_bit == 0);
            return token | borrow_token_bit;
        }

        pub fn ownsBorrowToken(token: u32) bool {
            return token & borrow_token_bit != 0;
        }

        pub fn borrowTokenPayload(token: u32) u32 {
            std.debug.assert(ownsBorrowToken(token));
            return token & ~borrow_token_bit;
        }

        /// Descriptors that must never alias a retired request. Zero belongs
        /// to the listener. A local refusal leaves the next id available.
        /// Commit before another owner can report this id asynchronously.
        pub const FdIssuer = struct {
            next: u32 = 1,

            pub fn peek(self: FdIssuer) error{OutOfFds}!i32 {
                if (self.next == 0) return error.OutOfFds;
                return Namespace.fdFromId(self.next) catch return error.OutOfFds;
            }

            pub fn commit(self: *FdIssuer, fd: i32) void {
                std.debug.assert(Namespace.fdId(fd) == self.next);
                self.next += 1;
            }
        };

        /// How this adapter names one row on both channels it shares with the
        /// backend it wraps. A synthetic handle carries the row id inside the
        /// namespace's fd prefix, and an internal completion carries the row
        /// id above the operation it retires. `Op` is the adapter's internal
        /// operation enum. Its values must fit the three low user-data bits.
        ///
        /// Row ids are reserved here too, wrapping through the namespace so a
        /// long-lived backend never runs out, and skipping any id a live or
        /// still-opening row holds. A backend that must never reuse an id
        /// because the id doubles as a request token toward another owner
        /// uses `FdIssuer` instead.
        pub fn RowIdentity(comptime Op: type) type {
            comptime {
                for (@typeInfo(Op).@"enum".field_values) |field_value| {
                    if (field_value >= 8)
                        @compileError(@typeName(Op) ++ " must encode every internal operation in three bits");
                }
            }
            return struct {
                pub const ConnId = u32;

                pub const fdFromId = Namespace.fdFromId;

                pub fn idFromFd(fd: i32) ?ConnId {
                    if (!Namespace.ownsFd(fd)) return null;
                    return @intCast(Namespace.fdId(fd));
                }

                pub fn userData(operation: Op, row: ConnId) u64 {
                    return Namespace.userData((@as(u64, row) << 3) | @backingInt(operation));
                }

                pub const owns = Namespace.ownsUserData;

                pub fn id(user_data: u64) ConnId {
                    return @intCast(Namespace.userDataPayload(user_data) >> 3);
                }

                pub fn op(user_data: u64) Op {
                    return @fromBackingInt(@intCast(@as(u3, @truncate(Namespace.userDataPayload(user_data)))));
                }

                /// Reserve one row id no live or still-opening row holds.
                /// `occupied` answers `contains(id)` for every table that
                /// keys a row by this id, so an id a losing dial still owns
                /// cannot be handed to a fresh row.
                pub fn reserveId(next_id: *ConnId, occupied: anytype) error{TooManyConnections}!ConnId {
                    var remaining: u64 = Namespace.max_fd_id;
                    while (remaining != 0) : (remaining -= 1) {
                        const candidate = next_id.*;
                        next_id.* = if (candidate == Namespace.max_fd_id) 1 else candidate + 1;
                        if (!occupied.contains(candidate)) return candidate;
                    }
                    return error.TooManyConnections;
                }
            };
        }
    };
}

/// What a `submitPoll` waits for. `listener` is `readable` on a descriptor
/// that is a listening socket, whatever the provider made it from. Every
/// backend treats it as `readable`, and the io_uring backend keeps it out of
/// the ring (see `uring.zig`).
///
/// A descriptor polled `readable` is never a listening socket. The io_uring
/// backend holds a ring poll's socket until the poll completes, so a
/// listening socket held that way keeps its port bound after its process is
/// killed. A resident that watches a sibling descriptor, such as a provider's
/// multiplexed readiness descriptor, polls `readable` and so takes only
/// descriptors that are not listening sockets.
pub const Interest = enum { readable, writable, listener };

/// Compile-check the total backend surface once, before the loop calls it.
/// Soft optionality at call sites is forbidden: a missing member fails here,
/// not as a latent special case on one path.
pub fn validateBackend(comptime Backend: type) void {
    const required = .{
        "Fd",
        "ConnectTarget",
        "ListenTarget",
        "loopListenTarget",
        "ListenerAddress",
        "deinit",
        "openListener",
        "listenerAddress",
        "listenerPort",
        "closeFd",
        "closeCompletesArmed",
        "startDial",
        "shutdownFd",
        "wireFraming",
        "submitAccept",
        "listenerPending",
        "submitRecv",
        "submitSend",
        "submitCancel",
        "submitClose",
        "recycleBorrowed",
        "poll",
        "peek",
        "verifiedChannelKey",
        "applyKeepalive",
    };
    inline for (required) |name| {
        if (!@hasDecl(Backend, name))
            @compileError("completion Backend missing `" ++ name ++ "` — total contract, no optional dial/shutdown members");
    }
}

/// Compile-check that the netlayer resolver produces this backend's target.
/// Merely taking `resolve`'s type checks the half that never goes wrong. The
/// return payload check below catches a resolver bound to another backend.
pub fn validateDialResolver(comptime DialResolver: type, comptime ConnectTarget: type) void {
    if (!@hasDecl(DialResolver, "resolve"))
        @compileError("completion DialResolver missing `resolve` — OCapN locator → ConnectTarget");
    const info = @typeInfo(@TypeOf(DialResolver.resolve));
    if (info != .@"fn") @compileError("completion DialResolver.resolve must be a function");
    const returns = info.@"fn".return_type orelse
        @compileError("completion DialResolver.resolve must have a concrete return type");
    const payload = switch (@typeInfo(returns)) {
        .error_union => |eu| eu.payload,
        else => returns,
    };
    if (payload != ConnectTarget)
        @compileError("completion DialResolver.resolve must return " ++ @typeName(ConnectTarget) ++
            ", found " ++ @typeName(payload));
}

/// One backend-owned payload lent with a completion.
pub const Borrowed = struct {
    pub const Kind = enum(u8) { none, recv, failure, carrier_failure };

    ptr: ?*const anyopaque = null,
    len: usize = 0,
    token: u32 = 0,
    kind: Kind = .none,
    /// Stable carrier phase for a plain borrowed chain, or for a scalar
    /// failure with no retained payload. This occupies descriptor padding.
    /// `Completion` remains pinned at 48 bytes.
    carrier_phase: ?carrier_failure.Phase = null,

    pub fn recv(bytes: []const u8, token: u32) Borrowed {
        return .{ .ptr = bytes.ptr, .len = bytes.len, .token = token, .kind = .recv };
    }

    pub fn failure(chain: *const foundation.FailureChain, token: u32) Borrowed {
        return .{ .ptr = chain, .token = token, .kind = .failure };
    }

    pub fn carrierFailure(failure_value: *const carrier_failure.Failure, token: u32) Borrowed {
        return .{ .ptr = failure_value, .token = token, .kind = .carrier_failure };
    }

    pub fn phaseOnly(phase: carrier_failure.Phase) Borrowed {
        return .{ .carrier_phase = phase };
    }

    pub fn withPhase(self: Borrowed, phase: carrier_failure.Phase) Borrowed {
        var result = self;
        result.carrier_phase = phase;
        return result;
    }

    pub fn recvBytes(self: Borrowed) ?[]const u8 {
        if (self.kind != .recv) return null;
        const ptr: [*]const u8 = @ptrCast(self.ptr orelse unreachable);
        return ptr[0..self.len];
    }

    pub fn failureChain(self: Borrowed) ?*const foundation.FailureChain {
        return switch (self.kind) {
            .failure => failure: {
                std.debug.assert(self.len == 0);
                break :failure @ptrCast(@alignCast(self.ptr orelse unreachable));
            },
            .carrier_failure => &self.carrierFailureValue().?.chain,
            .none, .recv => null,
        };
    }

    pub fn carrierFailureValue(self: Borrowed) ?*const carrier_failure.Failure {
        if (self.kind != .carrier_failure) return null;
        std.debug.assert(self.len == 0);
        return @ptrCast(@alignCast(self.ptr orelse unreachable));
    }

    pub fn carrierPhase(self: Borrowed) ?carrier_failure.Phase {
        if (self.carrierFailureValue()) |failure_value| return failure_value.phase;
        return self.carrier_phase;
    }

    pub fn active(self: Borrowed) bool {
        return self.kind != .none;
    }
};

/// One finished operation reported by a backend: `result` follows the
/// underlying syscall's sign convention and `user_data` identifies the exact
/// submitted operation.
pub const Completion = struct {
    pub const FailureSource = enum { independent, terminal_io };

    user_data: u64,
    result: i32,
    /// Typed primary when `result < 0`. Backends without a more specific cause
    /// leave this null. The loop supplies an operation-specific fallback.
    failure: ?anyerror = null,
    /// Successful accept result when a userspace adapter's synthetic handle
    /// can be negative. Ordinary non-negative OS fds may remain in `result`.
    accepted_fd: ?i32 = null,
    /// Backend-owned data borrowed until `recycleBorrowed` receives this exact
    /// completion. Receive bytes and a structured cold-path failure share one
    /// descriptor: neither inflates every completion or connection for the
    /// other's mutually exclusive payload.
    borrowed: Borrowed = .{},
    /// Pool pressure, not channel failure. The loop parks and re-arms the read
    /// after another completion returns a buffer.
    recv_no_buffer: bool = false,
    /// A shared terminal cause settles multiple I/O operations on one row.
    /// A retired arrival failed after acceptance and leaves its listener usable.
    failure_origin: enum { operation, terminal_io, retired_arrival } = .operation,

    /// A receive that ended under memory pressure: `recv_no_buffer`, or a
    /// failure of `error.OutOfMemory`, whether the pool's allocator refused or
    /// the kernel reported ENOMEM. It establishes only that the receive could
    /// not lend a buffer. Signal consumers can still drain into stack storage.
    pub fn receiveMemoryPressure(self: Completion) bool {
        if (self.recv_no_buffer) return true;
        const cause = self.failure orelse return false;
        return cause == error.OutOfMemory;
    }
};

comptime {
    // Completion arrays and adapter-held records multiply this value across
    // the scale path. A richer failure seam must reuse the existing borrowed
    // payload storage rather than silently taxing every live connection.
    std.debug.assert(@sizeOf(Completion) == 48);
}

/// Project a platform errno once onto the transport-neutral failure value.
pub fn failureFromErrno(errno: std.posix.E) anyerror {
    return switch (errno) {
        .CONNABORTED => error.ConnectionAborted,
        .CONNREFUSED => error.ConnectionRefused,
        .CONNRESET => error.ConnectionResetByPeer,
        .TIMEDOUT => error.TimedOut,
        .NETDOWN => error.NetworkDown,
        .NETUNREACH => error.NetworkUnreachable,
        .HOSTUNREACH => error.HostUnreachable,
        .PIPE => error.BrokenPipe,
        .CANCELED => error.Canceled,
        .BADF => error.InvalidFileDescriptor,
        .NOMEM => error.OutOfMemory,
        .NOSPC, .NOBUFS => error.SystemResources,
        .MFILE => error.ProcessFdQuotaExceeded,
        .NFILE => error.SystemFdQuotaExceeded,
        else => error.Unexpected,
    };
}

/// One adapter pass over its caller's `out`. The adapter drains what it
/// already owes into `out` first, reaps the backend it wraps into the room
/// after that, and settles the reaped records here: each one
/// `Owner.ownsCompletion` names goes to `Owner.dispatchOwned(ctx, record)`,
/// which projects what it owes onto the adapter's ready queue, and every
/// other record keeps its place, moved up over the owned ones. The count
/// left comes back, and the adapter drains the projections into the room
/// after it.
///
/// No record is copied on the way through an adapter that owns none of
/// them, and an adapter's own record never reaches its caller. What was
/// owed earlier leaves first, so a flood on wrapped connections cannot
/// starve the adapter's own, and each connection's records keep their
/// order: a wrapped connection's never enter the ready queue, and an
/// adapter connection's projections leave it as they were owed. A dispatch
/// that fails returns at once and the pass is lost with it, as a refused
/// poll is.
/// Hand a pass to the backend an adapter wraps, unchanged: the caller's room
/// and the caller's wait. An adapter takes this path when nothing of its own
/// is open, armed, or owed, so no record the backend returns can be the
/// adapter's and no chore is due. Only the adapter knows its rows, so its own
/// predicate names those conditions, and every one is a table count or a
/// flag the adapter already keeps, never a scan.
pub fn passThrough(inner: anytype, out: []Completion, wait_ms: ?i32) !usize {
    return if (wait_ms) |timeout_ms| inner.poll(out, timeout_ms) else inner.peek(out);
}

pub fn keepForeign(out: []Completion, n: usize, comptime Owner: type, ctx: anytype) !usize {
    var kept: usize = 0;
    for (out[0..n]) |record| {
        if (Owner.ownsCompletion(record.user_data)) {
            try Owner.dispatchOwned(ctx, record);
        } else {
            out[kept] = record;
            kept += 1;
        }
    }
    return kept;
}

/// Cursor-backed queue shared by readiness backends and transport adapters.
///
/// Sliding the remainder after each fixed-batch drain is quadratic over a
/// burst. Advancing a cursor makes the whole burst O(M). Compacting only when
/// the dead prefix outgrows the live suffix bounds retained storage by backlog
/// rather than process uptime.
pub const ReadyQueue = struct {
    items: std.ArrayList(Completion) = .empty,
    /// Prefix already moved to the caller. It resets with the list when empty.
    head: usize = 0,
    /// Seats held by admitted operations: capacity `appendReserved` spends
    /// without a fallible step, so a completion that must be published after
    /// its admission (a cancellation, a close) cannot fail for room.
    reserved: usize = 0,

    pub fn deinit(self: *ReadyQueue, allocator: std.mem.Allocator) void {
        self.items.deinit(allocator);
        self.head = 0;
        self.reserved = 0;
    }

    /// Hold `count` more seats.
    pub fn reserve(self: *ReadyQueue, allocator: std.mem.Allocator, count: usize) !void {
        try self.ensureUnusedCapacity(allocator, count);
        self.reserved += count;
    }

    /// Room for `count` records beyond every held seat, holding none.
    pub fn ensureUnusedCapacity(self: *ReadyQueue, allocator: std.mem.Allocator, count: usize) !void {
        const total = std.math.add(usize, self.reserved, count) catch return error.OutOfMemory;
        try self.items.ensureUnusedCapacity(allocator, total);
    }

    /// Give back `count` held seats unused.
    pub fn release(self: *ReadyQueue, count: usize) void {
        std.debug.assert(self.reserved >= count);
        self.reserved -= count;
    }

    /// Publish a record into one held seat.
    pub fn appendReserved(self: *ReadyQueue, c: Completion) void {
        self.release(1);
        self.appendAssumeCapacity(c);
    }

    pub fn len(self: *const ReadyQueue) usize {
        return self.items.items.len - self.head;
    }

    pub fn append(self: *ReadyQueue, allocator: std.mem.Allocator, c: Completion) !void {
        try self.ensureUnusedCapacity(allocator, 1);
        self.appendAssumeCapacity(c);
    }

    pub fn appendAssumeCapacity(self: *ReadyQueue, c: Completion) void {
        std.debug.assert(self.items.unusedCapacitySlice().len > self.reserved);
        self.items.appendAssumeCapacity(c);
    }

    /// The caller sees queued records first, then the inner backend's
    /// records, then any new ones the adapter produced. Leave the prefix
    /// in the queue until the fallible inner poll has succeeded.
    pub const Batch = struct {
        queue: *ReadyQueue,
        out: []Completion,
        prefix: usize,

        pub fn room(batch: Batch, limit: usize) []Completion {
            const rest = batch.out[batch.prefix..];
            return rest[0..@min(rest.len, limit)];
        }

        pub fn finish(batch: Batch, kept: usize) usize {
            const prefix = batch.queue.drain(batch.out[0..batch.prefix]);
            std.debug.assert(prefix == batch.prefix);
            const n = prefix + kept;
            return n + batch.queue.drain(batch.out[n..]);
        }
    };

    pub fn begin(self: *ReadyQueue, out: []Completion) Batch {
        return .{ .queue = self, .out = out, .prefix = @min(self.len(), out.len) };
    }

    pub fn drain(self: *ReadyQueue, out: []Completion) usize {
        const n = @min(self.len(), out.len);
        if (n == 0) return 0;
        @memcpy(out[0..n], self.items.items[self.head..][0..n]);
        self.head += n;
        const rest = self.items.items.len - self.head;
        if (rest == 0) {
            self.items.clearRetainingCapacity();
            self.head = 0;
        } else if (self.head >= rest) {
            // Halving the dead prefix each time keeps total copied records
            // linear over the burst while reclaiming space in a never-empty
            // queue.
            @memmove(self.items.items[0..rest], self.items.items[self.head..]);
            self.items.shrinkRetainingCapacity(rest);
            self.head = 0;
        }
        return n;
    }
};
