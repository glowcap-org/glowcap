//! Ownership for blocking adapter operations that must be cancelable by a
//! parent handle on another thread.
//!
//! An operation has two parties. Its task belongs to the owner, which starts,
//! cancels, and joins it. Its holder is whoever `startCancelable` returned OK
//! to. `retire` runs exactly once, after the task is joined and the holder has
//! released the operation through `reap` or `cancel`. Shutdown cancels and
//! joins tasks and never releases on a holder's behalf, so an operation a
//! holder still names stays alive until that holder lets it go.
//!
//! `std.Io.Group` supplies structured cancellation, but `Group.cancel` joins its
//! tasks. A foreign runtime must request that cancellation without parking its
//! reactor. Cancellation capacity is therefore reserved when the owner is
//! created: one worker joins every task and runs every `retire`, before and
//! after `shutdown`, and exits only at `join`.
//! A raw thread is used here: `std.Io.Group.async` is allowed to execute
//! eagerly under resource pressure, which would park construction on the wait.
//! `join` is the release barrier: after it returns no admitted task can still
//! touch the parent or its `std.Io` backend.

const std = @import("std");
const builtin = @import("builtin");

const Io = std.Io;
const SpinLock = @import("sync.zig").SpinLock;

pub const OperationOwner = struct {
    const closing_bit = @as(usize, 1) << (@bitSizeOf(usize) - 1);
    const admission_mask = closing_bit - 1;

    io: Io,
    group: Io.Group = .init,
    /// High bit seals admission. Low bits count callers inside `start` or
    /// `startCancelable`. Shutdown sets the high bit without waiting. The
    /// worker waits the low bits out before it sweeps, so every task started
    /// across a shutdown is registered by then and the sweep cancels it.
    admission: std.atomic.Value(usize) = .init(0),
    /// Set by `join`: the worker exits once admission and its queue drain.
    join_requested: std.atomic.Value(bool) = .init(false),
    cancel_thread: ?std.Thread = null,
    cancel_ready: Io.Semaphore = .{ .permits = 0 },
    operation_mutex: SpinLock = .{},
    active_operations: ?*CancelableOperation = null,
    queued_head: ?*CancelableOperation = null,
    queued_tail: ?*CancelableOperation = null,
    test_state: if (builtin.is_test) struct {
        on_registered: ?white_box.Hook = null,
        on_drained: ?white_box.Hook = null,
        retired: std.atomic.Value(usize) = .init(0),
        passes: std.atomic.Value(usize) = .init(0),
    } else struct {} = .{},

    /// Initialize at the owner's final address. Reserving the cancellation
    /// worker here makes `shutdown` infallibly nonblocking later. Callers must
    /// refuse construction if concurrency is unavailable. This is one worker
    /// per blocking operation owner, not per connection or session.
    pub fn init(self: *OperationOwner, io: Io) error{ConcurrencyUnavailable}!void {
        self.* = .{ .io = io };
        self.cancel_thread = std.Thread.spawn(.{}, cancelWorker, .{self}) catch
            return error.ConcurrencyUnavailable;
    }

    /// Admit one task while the owner is open. The task's arguments must remain
    /// alive until its own completion signal fires. Shutdown cancels it.
    pub fn start(
        self: *OperationOwner,
        comptime function: anytype,
        args: std.meta.ArgsTuple(@TypeOf(function)),
    ) error{ Closing, ConcurrencyUnavailable }!void {
        try self.acquireAdmission();
        defer self.releaseAdmission();
        try self.group.concurrent(self.io, function, args);
    }

    /// Start one independently cancelable blocking operation. On OK the caller
    /// holds it, and `operation` and `context` must remain alive until
    /// `retire` runs, which is after the caller's `reap` or `cancel`. A refusal
    /// hands nothing to the owner: the caller keeps `context` and nothing
    /// retires. The task runs on its own unit of concurrency (`Group.concurrent`
    /// never runs it inline), and a start that lands across `shutdown` has its
    /// task cancelled like every other.
    pub fn startCancelable(
        self: *OperationOwner,
        operation: *CancelableOperation,
        comptime function: anytype,
        args: std.meta.ArgsTuple(@TypeOf(function)),
        context: *anyopaque,
        retire: *const fn (*anyopaque) void,
    ) error{ Closing, ConcurrencyUnavailable }!void {
        try self.acquireAdmission();
        defer self.releaseAdmission();

        operation.* = .{
            .owner = self,
            .context = context,
            .retire_fn = retire,
        };
        self.operation_mutex.lock();
        operation.active_next = self.active_operations;
        self.active_operations = operation;
        self.operation_mutex.unlock();
        if (comptime builtin.is_test) {
            if (self.test_state.on_registered) |hook| {
                self.test_state.on_registered = null;
                hook.run(hook.ctx);
            }
        }

        const started = operation.group.concurrent(self.io, function, args);
        self.operation_mutex.lock();
        if (started) |_| {
            operation.task = .running;
            // Due only if its task released it already, or a sweep marked it.
            const post = self.scheduleLocked(operation);
            self.operation_mutex.unlock();
            if (post) self.cancel_ready.post(self.io);
        } else |err| {
            self.unlinkActiveLocked(operation);
            self.operation_mutex.unlock();
            operation.* = undefined;
            return err;
        }
    }

    /// Release the operation once its task finishes on its own. False means
    /// the holder already released it, or this is not its owner.
    pub fn reap(self: *OperationOwner, operation: *CancelableOperation) bool {
        return self.releaseOperation(operation, .reap);
    }

    /// Release the operation and cancel its task. False has `reap`'s meaning.
    pub fn cancel(self: *OperationOwner, operation: *CancelableOperation) bool {
        return self.releaseOperation(operation, .cancel);
    }

    /// Seal admission and request cancellation of every task without waiting
    /// on the caller's thread. Idempotent, lock-free, and allocation-free: the
    /// worker was reserved by `init`, so resource pressure or a racing
    /// admission cannot turn shutdown into a synchronous group join. Held
    /// operations stay alive until their holders release them.
    pub fn shutdown(self: *OperationOwner) void {
        const previous = self.admission.fetchOr(closing_bit, .acq_rel);
        if (previous & closing_bit != 0) return;
        self.cancel_ready.post(self.io);
    }

    /// Complete shutdown and join every admitted task. Idempotent. Call it
    /// after every holder released its operations, before releasing the owner
    /// storage or the `Io` implementation it borrows. An operation still held
    /// here is an embedder that released this runtime before the driver using
    /// it: debug builds assert, and that operation never retires.
    pub fn join(self: *OperationOwner) void {
        self.shutdown();
        self.join_requested.store(true, .release);
        self.cancel_ready.post(self.io);
        if (self.cancel_thread) |thread| {
            thread.join();
            self.cancel_thread = null;
        }
    }

    fn releaseAdmission(self: *OperationOwner) void {
        const previous = self.admission.fetchSub(1, .release);
        std.debug.assert(previous & admission_mask != 0);
    }

    fn cancelWorker(self: *OperationOwner) void {
        var swept = false;
        while (true) {
            self.cancel_ready.waitUncancelable(self.io);
            // Read first. `join` seals admission before it stores this, so a
            // pass that sees it also sees the seal below and sweeps. `join`
            // also comes after every release, so the drain below sees them all.
            const joining = self.join_requested.load(.acquire);
            if (!swept and self.admission.load(.acquire) & closing_bit != 0) {
                self.sweep();
                swept = true;
            }
            self.drainOperationQueue();
            if (comptime builtin.is_test) {
                _ = self.test_state.passes.fetchAdd(1, .acq_rel);
                if (self.test_state.on_drained) |hook| {
                    self.test_state.on_drained = null;
                    hook.run(hook.ctx);
                }
            }
            if (!joining) continue;

            self.operation_mutex.lock();
            const active = self.active_operations;
            self.operation_mutex.unlock();
            std.debug.assert(active == null); // every holder released before `join`
            std.debug.assert(swept); // `join` sealed admission before asking for this exit
            return;
        }
    }

    /// Cancel every task once admission is sealed. A racer between its
    /// admission and its start holds the low bits only across
    /// `Group.concurrent`, which assigns a unit of concurrency or refuses and
    /// never runs the task inline. Once they drain, every task is registered
    /// and no other can be. A CPU hint is infallible and avoids turning
    /// scheduler refusal into an unreportable cancellation-worker failure.
    fn sweep(self: *OperationOwner) void {
        while (self.admission.load(.acquire) & admission_mask != 0) std.atomic.spinLoopHint();
        self.operation_mutex.lock();
        var current = self.active_operations;
        while (current) |operation| : (current = operation.active_next) {
            operation.cancel_requested = true;
            _ = self.scheduleLocked(operation);
        }
        self.operation_mutex.unlock();
        self.drainOperationQueue();
        // The plain `start` tasks, which no holder releases.
        self.group.cancel(self.io);
    }

    fn acquireAdmission(self: *OperationOwner) error{ Closing, ConcurrencyUnavailable }!void {
        var state = self.admission.load(.acquire);
        while (true) {
            if (state & closing_bit != 0) return error.Closing;
            if (state & admission_mask == admission_mask)
                return error.ConcurrencyUnavailable;
            if (self.admission.cmpxchgWeak(state, state + 1, .acquire, .monotonic)) |observed| {
                state = observed;
                continue;
            }
            return;
        }
    }

    fn releaseOperation(self: *OperationOwner, operation: *CancelableOperation, release: CancelableOperation.Release) bool {
        self.operation_mutex.lock();
        if (operation.owner != self or operation.release != null) {
            self.operation_mutex.unlock();
            return false;
        }
        operation.release = release;
        const post = self.scheduleLocked(operation);
        self.operation_mutex.unlock();
        if (post) self.cancel_ready.post(self.io);
        return true;
    }

    /// The one place that decides an operation needs the worker: a running
    /// task with a release or a cancellation to act on, or a joined task its
    /// holder released. A starting operation is scheduled by its start, and a
    /// joining one is finished by the worker already holding it. True means
    /// it was queued now and the worker needs a post.
    fn scheduleLocked(self: *OperationOwner, operation: *CancelableOperation) bool {
        if (operation.queued) return false;
        const due = switch (operation.task) {
            .starting, .joining => false,
            .running => operation.release != null or operation.cancel_requested,
            .joined => operation.release != null,
        };
        if (!due) return false;
        operation.queued = true;
        operation.queue_next = null;
        if (self.queued_tail) |tail| tail.queue_next = operation else self.queued_head = operation;
        self.queued_tail = operation;
        return true;
    }

    /// Join each queued task, then retire it if its holder has released it.
    /// A joined task its holder still names stays active until the release.
    fn drainOperationQueue(self: *OperationOwner) void {
        while (true) {
            self.operation_mutex.lock();
            const operation = self.queued_head orelse {
                self.queued_tail = null;
                self.operation_mutex.unlock();
                return;
            };
            self.queued_head = operation.queue_next;
            if (self.queued_head == null) self.queued_tail = null;
            operation.queued = false;

            if (operation.task == .running) {
                operation.task = .joining;
                const cancel_task = operation.cancel_requested or operation.release == .cancel;
                self.operation_mutex.unlock();
                if (cancel_task) {
                    operation.group.cancel(self.io);
                } else {
                    // A reap after shutdown cancelled the task still joins:
                    // `Canceled` means the group joined and its resources are
                    // gone, the one typed successful cleanup outcome.
                    operation.group.await(self.io) catch |err| switch (err) {
                        error.Canceled => {},
                    };
                }
                self.operation_mutex.lock();
                operation.task = .joined;
            }
            const released = operation.release != null;
            if (released) self.unlinkActiveLocked(operation);
            self.operation_mutex.unlock();
            if (released) {
                if (comptime builtin.is_test) _ = self.test_state.retired.fetchAdd(1, .acq_rel);
                operation.retire_fn(operation.context);
            }
        }
    }

    /// Every registered operation stays linked until its start is refused or
    /// the worker retires it, and each happens once.
    fn unlinkActiveLocked(self: *OperationOwner, operation: *CancelableOperation) void {
        var link = &self.active_operations;
        while (link.*) |candidate| {
            if (candidate == operation) {
                link.* = candidate.active_next;
                return;
            }
            link = &candidate.active_next;
        }
        unreachable;
    }
};

/// Test-build seam. Absent from every non-test build.
pub const white_box = if (builtin.is_test) struct {
    pub const Hook = struct {
        ctx: *anyopaque,
        run: *const fn (*anyopaque) void,
    };

    /// Run `hook` once, on the starting thread, after the next
    /// `startCancelable` registers its operation and before its task starts.
    pub fn onNextRegistered(owner: *OperationOwner, hook: Hook) void {
        owner.test_state.on_registered = hook;
    }

    /// Run `hook` once, on the worker, after its next drain and before it
    /// decides whether to exit.
    pub fn onNextDrained(owner: *OperationOwner, hook: Hook) void {
        owner.test_state.on_drained = hook;
    }

    /// Whether `join` has been requested.
    pub fn joinRequested(owner: *const OperationOwner) bool {
        return owner.join_requested.load(.acquire);
    }

    /// Operations the owner has retired.
    pub fn retired(owner: *const OperationOwner) usize {
        return owner.test_state.retired.load(.acquire);
    }

    /// Worker passes completed: one per wake that drained the queue.
    pub fn passes(owner: *const OperationOwner) usize {
        return owner.test_state.passes.load(.acquire);
    }

    /// Whether the worker has joined `operation`'s task.
    pub fn joined(operation: *CancelableOperation) bool {
        operation.owner.operation_mutex.lock();
        defer operation.owner.operation_mutex.unlock();
        return operation.task == .joined;
    }

    /// Operations registered and not yet retired.
    pub fn active(owner: *OperationOwner) usize {
        owner.operation_mutex.lock();
        defer owner.operation_mutex.unlock();
        var count: usize = 0;
        var current = owner.active_operations;
        while (current) |operation| : (current = operation.active_next) count += 1;
        return count;
    }
} else struct {};

/// Intrusive task ownership embedded in an attempt. It adds no heap allocation.
/// Every field past `retire_fn` is read and written under the owner's
/// `operation_mutex`.
pub const CancelableOperation = struct {
    owner: *OperationOwner,
    group: Io.Group = .init,
    context: *anyopaque,
    retire_fn: *const fn (*anyopaque) void,
    active_next: ?*CancelableOperation = null,
    queue_next: ?*CancelableOperation = null,
    task: Task = .starting,
    /// What the holder asked for when it let go. Null while it holds on.
    release: ?Release = null,
    /// Shutdown asked for the task's cancellation.
    cancel_requested: bool = false,
    /// In the worker's queue.
    queued: bool = false,

    const Task = enum {
        /// Registered, and `Group.concurrent` has not returned.
        starting,
        running,
        /// The worker is cancelling or awaiting it.
        joining,
        joined,
    };
    const Release = enum { reap, cancel };
};

/// One task-to-caller completion edge. Result fields written before `signal`
/// are visible after `wait`. The task and caller may use different OS threads.
pub const OperationLatch = struct {
    mutex: Io.Mutex = .init,
    condition: Io.Condition = .init,
    finished: bool = false,

    pub fn signal(self: *OperationLatch, io: Io) void {
        self.mutex.lockUncancelable(io);
        self.finished = true;
        self.condition.signal(io);
        self.mutex.unlock(io);
    }

    pub fn wait(self: *OperationLatch, io: Io) void {
        self.mutex.lockUncancelable(io);
        while (!self.finished) self.condition.waitUncancelable(io, &self.mutex);
        self.mutex.unlock(io);
    }
};
