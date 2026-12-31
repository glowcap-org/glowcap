//! The dial side of `net.completion_resident`: starting a connect through the
//! transport policy, finishing it into an admitted connection, and canceling
//! one the runtime no longer wants.

const std = @import("std");

const foundation = @import("foundation");
const model = @import("model");
const netlayer = @import("../netlayer.zig");
const resident_mod = @import("../multiplexed_resident.zig");
const completions = @import("completions.zig");
const userData = completions.userData;

pub fn Machine(comptime Self: type, comptime Policy: type) type {
    return struct {
        const Teardown = @import("teardown.zig").Machine(Self);

        fn of(ctx: *anyopaque) *Self {
            return @ptrCast(@alignCast(ctx));
        }

        pub fn startConnect(
            ctx: *anyopaque,
            request_id: usize,
            locator: model.PeerLocator,
            options: netlayer.OperationOptions,
            _: netlayer.DialOrigin,
        ) resident_mod.RawDialStartOutcome {
            const self = of(ctx);
            defer self.pump();
            options.requireInherited() catch |err| return .{ .failed = .init(err) };
            const target = Policy.resolve(locator) catch |err| return .{ .failed = dialFailure(err) };
            if (request_id > Self.Completions.max_id) return .{ .failed = .init(error.InvalidOptions) };
            const slot = self.dials.getOrPut(self.allocator, request_id) catch |err| return .{ .failed = .init(err) };
            if (slot.found_existing) return .{ .failed = .init(error.InvalidOptions) };
            const fd = self.backend.startDial(userData(.connect, request_id), target) catch |err| {
                self.dials.removeByPtr(slot.key_ptr);
                return .{ .failed = dialFailure(err) };
            };
            slot.value_ptr.* = .{ .fd = fd, .state = .connecting };
            return .admitted;
        }

        /// Keeps the exact cause in the chain and classifies it on the
        /// closed retry axis. A cause outside that axis is a lost connection,
        /// except an unroutable locator and a provider that broke its contract
        /// or lacks the verb, which no retry repairs.
        fn dialFailure(err: anyerror) netlayer.DialFailure {
            const classification: netlayer.DialError = switch (err) {
                error.InvalidAddress,
                error.InvalidOptions,
                error.WouldBlock,
                error.ConnectionRefused,
                error.NetworkUnreachable,
                error.TimedOut,
                error.ConnectionLost,
                error.SocketConfigurationFailed,
                error.WakeNudgeFailed,
                error.OutOfMemory,
                => |known| known,
                error.UnknownTransport, error.AddressNotAvailable => error.InvalidAddress,
                error.ProviderContract, error.OperationUnsupported => error.InvalidOptions,
                else => error.ConnectionLost,
            };
            return .fromChain(classification, .init(err));
        }

        pub fn finishConnect(ctx: *anyopaque, request_id: usize) resident_mod.RawDialFinishOutcome {
            const self = of(ctx);
            defer self.pump();
            const entry = self.dials.getEntry(request_id) orelse
                return .{ .failed = .init(error.InvalidOptions) };
            const dial = entry.value_ptr;
            const fd = dial.fd;
            switch (dial.state) {
                .connected => self.dials.removeByPtr(entry.key_ptr),
                .failed => |err| {
                    self.dials.removeByPtr(entry.key_ptr);
                    self.backend.closeFd(fd);
                    var failure = dialFailure(err);
                    if (self.dial_failures.fetchRemove(request_id)) |kept| failure.chain = kept.value;
                    return .{ .failed = failure };
                },
                .connecting, .cancelling => {
                    // An early claim consumes the caller's request, but
                    // retirement still owns any outstanding completions.
                    self.latch(error.ProviderContract);
                    if (dial.state == .connecting) _ = Teardown.cancelPendingDial(self, request_id, dial);
                    return .{ .failed = .fromChain(error.InvalidOptions, .init(error.ProviderContract)) };
                },
            }
            const id = self.adopt(fd) catch |err| {
                self.backend.closeFd(fd);
                return .{ .failed = dialFailure(err) };
            };
            return .{ .connected = id };
        }

        pub fn cancelConnect(ctx: *anyopaque, request_id: usize) ?foundation.FailureChain {
            const self = of(ctx);
            defer self.pump();
            const dial = self.dials.getPtr(request_id) orelse return null;
            switch (dial.state) {
                .cancelling => |failure| {
                    if (dial.inflight != 0) return null;
                    std.debug.assert(self.dials.remove(request_id));
                    const cause = failure orelse return null;
                    if (self.dial_failures.fetchRemove(request_id)) |kept| return kept.value;
                    return .init(cause);
                },
                .connected, .failed => {
                    self.backend.closeFd(dial.fd);
                    std.debug.assert(self.dials.remove(request_id));
                    // idempotent: only a failed dial kept a chain.
                    _ = self.dial_failures.remove(request_id);
                    return null;
                },
                .connecting => return Teardown.cancelPendingDial(self, request_id, dial),
            }
        }
    };
}
