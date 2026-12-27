//! Shared owner context for driver-side provider adapters.
//!
//! The registry owns package validation and publication. Adapter leaves borrow
//! this context for allocation, runtime failure reporting, and exact C callback
//! contract handling without importing the registry facade back.

const std = @import("std");

const foundation = @import("foundation");
const net = @import("net");
const driver = @import("driver");
const provider_failure = @import("../provider_failure.zig");

const shared = @import("c_abi_shared");

const GLOWCAP_OK = shared.GLOWCAP_OK;

pub const operationFailureFromProvider = provider_failure.operation;
pub const failureChainFromProvider = provider_failure.chain;
pub const dialFailureFromProvider = provider_failure.dial;
pub const providerFailureIsEmpty = provider_failure.isEmpty;

pub const Owner = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    runtime: *driver.HostRuntime,
    /// The loop's consuming-release flag (`Instance.releasing`), borrowed so
    /// a teardown callback learns whether the C release is running it.
    releasing: *const std.atomic.Value(bool),
    /// Packages the consuming release has torn down and whose provider lease
    /// it still holds, in the order the runtime released them.
    held_leases: std.DoublyLinkedList = .{},

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        runtime: *driver.HostRuntime,
        releasing: *const std.atomic.Value(bool),
    ) Owner {
        return .{ .allocator = allocator, .io = io, .runtime = runtime, .releasing = releasing };
    }

    /// Append a fresh teardown failure to the runtime result the consuming C
    /// release returns, and report whether it did. Outside that release the
    /// failure stays with its caller, which projects it.
    pub fn claimReleaseFailure(self: *Owner, failure: driver.OperationFailure) bool {
        if (!self.releasing.load(.monotonic)) return false;
        self.runtime.noteTerminalOperationFailure(failure);
        return true;
    }

    pub fn failContract(self: *Owner, message: []const u8) void {
        self.runtime.failProviderContract();
        shared.setLastError("driver: transport provider contract violation: {s}", .{message});
    }

    /// A success status accompanied by a well-formed failure report is still a
    /// contract violation, but the report remains an observed provider fact.
    /// Retain it and any rollback consequence behind ProviderContract.
    pub fn retainContradictoryReport(
        self: *Owner,
        report: shared.GlowcapProviderFailure,
        cleanup: ?foundation.FailureChain,
    ) void {
        var reported = failureChainFromProvider(report.result, report) catch {
            if (cleanup) |failure| self.runtime.noteTerminalOperationFailure(.fromChain(failure));
            return;
        };
        if (cleanup) |failure| reported.noteChain(failure);
        self.runtime.noteTerminalOperationFailure(.fromChain(reported));
    }

    /// What a provider callback reported and who holds it. A `fresh` failure
    /// is a valid report no one has retained. A `retained` projection stands
    /// for a contract failure already latched on the runtime, so adding it to
    /// the runtime result again would repeat it.
    const CallbackReport = union(enum) {
        none,
        fresh: driver.OperationFailure,
        retained: driver.OperationFailure,
    };

    /// What a callback's status and report say, before anyone holds it.
    const Verdict = union(enum) {
        none,
        failure: driver.OperationFailure,
        /// Failure data beside a success status.
        contradictory,
        /// A failure status whose report is malformed.
        invalid,
    };

    fn verdict(code: i32, report: shared.GlowcapProviderFailure) Verdict {
        if (code == GLOWCAP_OK) return if (providerFailureIsEmpty(report)) .none else .contradictory;
        // tolerant: a malformed report names no cause, and `.invalid` becomes the contract failure.
        return .{ .failure = operationFailureFromProvider(code, report) catch return .invalid };
    }

    pub fn providerCallbackReport(
        self: *Owner,
        code: i32,
        report: shared.GlowcapProviderFailure,
        operation: []const u8,
    ) CallbackReport {
        switch (verdict(code, report)) {
            .none => return .none,
            .failure => |failure| return .{ .fresh = failure },
            .contradictory => {
                self.failContract("provider callback reported failure data on success");
                self.retainContradictoryReport(report, null);
            },
            .invalid => {
                self.failContract("provider callback returned an invalid structured failure");
                shared.setLastError("driver: invalid structured failure from {s}", .{operation});
            },
        }
        return .{ .retained = driver.OperationFailure.fromError(error.ProviderContract) };
    }

    /// The failure of a provider release that ran after the runtime was torn
    /// down. Nothing is latched, because the release's caller holds the result.
    pub fn lateReleaseFailure(code: i32, report: shared.GlowcapProviderFailure) ?driver.OperationFailure {
        switch (verdict(code, report)) {
            .none => return null,
            .failure => |failure| return failure,
            .invalid => return .fromError(error.ProviderContract),
            .contradictory => {
                var broken = driver.OperationFailure.fromError(error.ProviderContract);
                if (failureChainFromProvider(report.result, report)) |reported|
                    broken.noteFailure(.fromChain(reported))
                else |_| {} // tolerant: a malformed report adds nothing to the contract failure.
                return broken;
            },
        }
    }

    /// The live projection of a callback report for a caller that refuses its
    /// own operation with it, whoever holds the retained copy.
    pub fn providerCallbackFailure(
        self: *Owner,
        code: i32,
        report: shared.GlowcapProviderFailure,
        operation: []const u8,
    ) ?driver.OperationFailure {
        return switch (self.providerCallbackReport(code, report, operation)) {
            .none => null,
            .fresh, .retained => |failure| failure,
        };
    }
};

pub fn listenerRestorationOutcome(
    owner: *Owner,
    callback: shared.transport_provider.GlowcapTransportListenerRestorationStateFn,
    listener_ctx: *anyopaque,
    out: []u8,
) net.netlayer.ListenerRestorationOutcome {
    var needed: usize = 0;
    var report = shared.transport_provider.emptyProviderFailure();
    const code = callback(
        listener_ctx,
        if (out.len == 0) null else out.ptr,
        out.len,
        &needed,
        &report,
    );
    const completed = (code == GLOWCAP_OK and needed <= out.len) or
        (code == shared.GLOWCAP_ERR_BUFFER_TOO_SMALL and needed > out.len);
    if (completed) {
        if (providerFailureIsEmpty(report)) return .{ .size = needed };
        owner.failContract("listener restoration state reported failure data on success");
        owner.retainContradictoryReport(report, null);
        return .{ .failed = .init(error.ProviderContract) };
    }
    const failure = failureChainFromProvider(code, report) catch {
        owner.failContract("listener restoration state returned an invalid structured failure");
        return .{ .failed = .init(error.ProviderContract) };
    };
    if (needed != 0) {
        owner.failContract("listener restoration state published a size on failure");
        owner.runtime.noteTerminalOperationFailure(.fromChain(failure));
    }
    return .{ .failed = failure };
}
