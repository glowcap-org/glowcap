//! The storage-engine contract and the backend derived from it. An engine is
//! transactions: `beginRead` yields a read transaction (`get`, `next`, `end`)
//! and `beginWrite` a write transaction (`get`, `next`, `put`, `remove`, then
//! `commit` or `abort`). `readerCapacity` reports how many read transactions
//! can be open at once, so a worker never runs more reads than the engine
//! admits.
//!
//! A backend is what the worker drives: `read`, `commit`, `lookup`, and
//! `recover`. All four derive from any engine once, so an engine implements no
//! record logic of its own. A write transaction also reports `usedBytes`, the
//! bytes the store would hold if it committed now, and the engine keeps the
//! `size.Account` its write transaction returns from `sizeAccount`. A commit
//! settles the prepared charge before releasing the writer. On refusal or
//! abort it settles false. On an unknown outcome it leaves the charge with
//! the fenced engine until recovery verifies the ticket and the receipt.
//!
//! Opening an engine is outside this contract. Rows borrow the transaction until its
//! next operation or end. The next operation may consume those slices as inputs
//! before retiring them.
const std = @import("std");
const transaction = @import("transaction.zig");
const residency = @import("residency.zig");
const names = @import("names.zig");
const size = @import("size.zig");

/// The result of a write transaction's commit. A refused commit is an error
/// instead, and the transaction then changed nothing. Every result finishes
/// the transaction. A repeated commit after a committed result answers it
/// again, and every operation after a refusal or an abort is `error.Closed`.
/// A refused put or remove applied nothing and ends the transaction the
/// same way, so a later commit can never apply part of a batch.
pub const Commit = enum { committed, unknown };

/// Durable engines keep an uncertain writer's charge until recovery.
pub const WriteState = union(enum) {
    active,
    finished: Commit,
    aborted,

    pub fn finish(self: *WriteState, account: *size.Account, next: WriteState) void {
        std.debug.assert(self.* == .active);
        switch (next) {
            .active => unreachable,
            .aborted => account.settle(false),
            .finished => |outcome| if (outcome == .committed) account.settle(true),
        }
        self.* = next;
    }
};

/// Every error a backend can put into a result: what the engines map their
/// own codes to, and what the derived operations and the core's batch and
/// name checks refuse with, including the open refusals a recovery that
/// reopens the engine meets. A result crosses from the archive that runs it
/// to the archive that completes it by name, and the completing archive
/// recovers its own error from this set. An engine that produces a name
/// outside it fails to compile at `failure`.
pub const Failure = error{
    Busy,
    Closed,
    Corrupt,
    DanglingReference,
    DuplicateMutation,
    ForeignDatabase,
    ForeignObject,
    Gone,
    InvalidBatch,
    InvalidLimits,
    InvalidRecord,
    KeyTooLong,
    MissingStore,
    NameChanged,
    NameCollision,
    NameTooLong,
    OutOfMemory,
    Overflow,
    ReaderCapacity,
    RecordTooLarge,
    RecoveryRequired,
    ReopenRequired,
    RevisionConflict,
    Rooted,
    StaleCompletion,
    StaleWriter,
    StorageCapacity,
    StorageFailure,
    TransactionCapacity,
    UnsupportedSchema,
    UnsupportedVersion,
    ValueTooLarge,
    WriteWouldBlock,
};

/// `err` as a member of `Failure`. A backend whose error set holds another
/// name is a compile error here, at the engine that produced it, naming
/// every such name.
pub fn failure(err: anytype) Failure {
    comptime {
        @setEvalBranchQuota(20_000);
        const produced = @typeInfo(@TypeOf(err)).error_set.error_names orelse @compileError("loam backend refuses with anyerror, which Failure cannot name");
        var outside: []const u8 = "";
        for (produced) |name| {
            for (@typeInfo(Failure).error_set.error_names.?) |member| {
                if (std.mem.eql(u8, name, member)) break;
            } else outside = outside ++ " " ++ name;
        }
        if (outside.len != 0) @compileError("loam backend refuses outside Failure:" ++ outside);
    }
    return err;
}

/// The smallest capacity an engine opens with. A map or file this small
/// holds the metadata row and a store's first records.
pub const min_capacity_bytes: usize = 1024 * 1024;

const read_operations = [_][]const u8{ "get", "next", "end" };
const write_operations = [_][]const u8{ "get", "next", "put", "remove", "usedBytes", "sizeAccount", "commit", "abort" };
const backend_operations = [_][]const u8{ "read", "commit", "lookup", "recover" };

/// The first operation `Engine` lacks, phrased for a compile error, or null.
pub fn missingOperation(comptime Engine: type) ?[]const u8 {
    if (!@hasDecl(Engine, "beginRead")) return "engine lacks beginRead";
    if (!@hasDecl(Engine, "beginWrite")) return "engine lacks beginWrite";
    if (!@hasDecl(Engine, "readerCapacity")) return "engine lacks readerCapacity";
    if (!@hasDecl(Engine, "ReadTransaction")) return "engine lacks ReadTransaction";
    if (!@hasDecl(Engine, "WriteTransaction")) return "engine lacks WriteTransaction";
    inline for (read_operations) |name| {
        if (!@hasDecl(Engine.ReadTransaction, name)) return "read transaction lacks " ++ name;
    }
    inline for (write_operations) |name| {
        if (!@hasDecl(Engine.WriteTransaction, name)) return "write transaction lacks " ++ name;
    }
    return null;
}

/// Refuse at compile time an engine that does not implement the contract.
pub fn checkEngine(comptime Engine: type) void {
    if (comptime missingOperation(Engine)) |missing| {
        @compileError("loam engine " ++ @typeName(Engine) ++ ": " ++ missing);
    }
}

/// The first of `read`, `commit`, `lookup`, and `recover` that `Backend` lacks.
pub fn missingBackendOperation(comptime Backend: type) ?[]const u8 {
    inline for (backend_operations) |name| {
        if (!@hasDecl(Backend, name)) return "backend lacks " ++ name;
    }
    return null;
}

/// Refuse at compile time a backend the worker cannot drive. A pointer type
/// stands for the type it points to.
pub fn checkBackend(comptime Backend: type) void {
    const Type = switch (@typeInfo(Backend)) {
        .pointer => |pointer| pointer.child,
        else => Backend,
    };
    if (comptime missingBackendOperation(Type)) |missing| {
        @compileError("loam backend " ++ @typeName(Type) ++ ": " ++ missing);
    }
}

/// The metadata row of an open transaction, or `error.Corrupt` when absent.
pub fn metadata(txn: anytype) !transaction.Metadata {
    return transaction.Metadata.decode((try txn.get(transaction.metadata_key)) orelse return error.Corrupt);
}

/// Answer a read inside an open transaction: check the ticket against the
/// metadata row, then copy the record into the request's buffer.
pub fn readRecord(txn: anytype, request: residency.Read) !residency.ReadResult {
    const meta = try metadata(txn);
    if (meta.store != request.ticket.store or meta.incarnation != request.ticket.incarnation or meta.revision != request.ticket.revision) return error.StaleCompletion;
    const bytes = (try txn.get(&request.id.key())) orelse return .missing;
    if (bytes.len > request.buffer.len) return error.RecordTooLarge;
    @memcpy(request.buffer[0..bytes.len], bytes);
    return .{ .found = .{ .length = bytes.len, .metadata = meta } };
}

/// `engine` is a pointer to any type that passes `checkEngine`.
pub fn read(engine: anytype, request: residency.Read) residency.ReadResult {
    var txn = engine.beginRead() catch |err| return .{ .failed = failure(err) };
    defer txn.end();
    return readRecord(&txn, request) catch |err| .{ .failed = failure(err) };
}

/// Apply the batch in one write transaction. A failed apply aborts, and a
/// refused commit changed nothing. Only an uncertain commit is `.unknown`.
///
/// The engine's size account decides whether the batch may grow the store
/// (`size.Account`). It costs two reads of the engine's measure for each
/// commit.
pub fn commit(engine: anytype, batch: transaction.Batch) transaction.Outcome {
    var txn = engine.beginWrite() catch |err| return .{ .unchanged = failure(err) };
    return commitWithin(&txn, batch) catch |err| .{ .unchanged = failure(err) };
}

/// The engine settles a prepared charge under the writer lock, before
/// releasing the transaction. On an unknown outcome recovery owns it.
fn commitWithin(txn: anytype, batch: transaction.Batch) !transaction.Outcome {
    errdefer txn.abort();
    const account: *size.Account = txn.sizeAccount();
    const held = try txn.usedBytes();
    account.observe(held);
    const applied = try batch.applySized(txn);
    const standing = try account.prepare(batch.ticket, applied.kind, try txn.usedBytes(), applied.next.collection.phase == .idle);
    return switch (try txn.commit()) {
        .committed => .{ .committed = .{ .metadata = applied.next, .size = standing } },
        .unknown => .unknown,
    };
}

pub fn lookup(engine: anytype, request: names.Lookup) names.Result {
    var txn = engine.beginRead() catch |err| return .{ .failed = failure(err) };
    defer txn.end();
    return request.read(&txn) catch |err| .{ .failed = failure(err) };
}

/// Read the receipt and size from the same snapshot, after the original
/// worker has stopped. A proposed write's size cannot establish what landed.
pub fn recover(batch: transaction.Batch, txn: anytype, standing: ?size.Standing) !transaction.Resolution {
    return batch.resolve(.{ .metadata = try metadata(txn), .size = standing });
}

/// Both the receipt and the engine's fresh byte count become authoritative
/// only after the durability barrier succeeds.
pub fn settleRecovery(account: *size.Account, result: transaction.Resolution, measured: u64) transaction.Resolution {
    account.settle(result == .committed);
    if (result == .unchanged) return .unchanged;
    account.observe(measured);
    return .{ .committed = .{ .metadata = result.committed.metadata, .size = account.standing() } };
}
