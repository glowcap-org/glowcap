//! C ABI glue shared by the driver-provider seam proofs
//! (`test/driver/transports/iroh_driver_provider`, `test/driver/transports/webrtc_driver_provider`): the
//! failure report for a driver call, and the cleanup and step helpers that turn
//! a return code into the driver's own `expectOk` verdict.
//!
//! Each proof keeps its own `expectOk`, because each prints a different
//! transport `last_error` beside the driver's, and hands it to `Glue`.
//!
//! Wired in `tools/build` as the `driver_provider` import of those two
//! executables, over the same `c_abi_shared` and `c_abi_driver` module
//! instances the archives share.

const std = @import("std");

const cs = @import("c_abi_shared");
const cdrv = @import("c_abi_driver");

/// Log the primary failure the driver recorded for a non-OK `rc`, and the
/// cleanup failure that followed it.
pub fn reportDriverFailure(label: []const u8, rc: i32, failure: cdrv.GlowcapDriverFailure) void {
    if (rc == cs.GLOWCAP_OK) return;
    const primary = if (failure.primary_name) |name| name[0..failure.primary_name_len] else "missing failure";
    std.log.err("{s}: {s} ({d})", .{ label, primary, rc });
    if (failure.secondary_name) |name| {
        std.log.err("{s}: cleanup: {s} ({d} consequences)", .{
            label,
            name[0..failure.secondary_name_len],
            failure.secondary_count,
        });
    }
}

/// A watch on the calls a driver makes to one provider's `shutdown`, so a
/// proof can say the close asked the provider and heard it finish. `tag`
/// tells one proof's watches apart.
pub fn ShutdownWatch(comptime tag: @EnumLiteral()) type {
    return struct {
        var entry: cs.GlowcapTransportProviderEntry = undefined;
        var table: cs.GlowcapMultiplexedTransport = undefined;
        var provider_shutdown: cs.multiplexed_transport.GlowcapMultiplexedShutdownFn = undefined;
        var calls: usize = 0;
        var waited: bool = false;
        var last: i32 = undefined;

        /// Put the watch in front of a one-entry multiplexed provider's
        /// `shutdown`, before the driver copies the table.
        pub fn install(provider: *cs.GlowcapTransportProvider) !void {
            if (provider.entry_count != 1) return error.UnexpectedProviderShape;
            entry = provider.entries.?[0];
            if (entry.execution_model != cs.GLOWCAP_TRANSPORT_EXEC_MULTIPLEXED) return error.UnexpectedProviderShape;
            const offered: *const cs.GlowcapMultiplexedTransport = @ptrCast(@alignCast(entry.implementation.?));
            table = offered.*;
            provider_shutdown = table.shutdown orelse return error.ProviderOffersNoShutdown;
            table.shutdown = watched;
            entry.implementation = &table;
            provider.entries = @ptrCast(&entry);
        }

        fn watched(ctx: ?*anyopaque, out_failure: ?*cs.GlowcapProviderFailure) callconv(.c) i32 {
            calls += 1;
            last = provider_shutdown(ctx, out_failure);
            if (last == cs.GLOWCAP_ERR_WOULD_BLOCK) waited = true;
            return last;
        }

        /// The driver asked, and the provider's last answer was that it had
        /// finished.
        pub fn expectFinished() !void {
            if (calls == 0) {
                std.log.err("the {s} driver never asked its provider to shut down", .{@tagName(tag)});
                return error.ShutdownNeverAsked;
            }
            if (last != cs.GLOWCAP_OK) {
                std.log.err("the {s} provider's shutdown last answered {d}", .{ @tagName(tag), last });
                return error.ShutdownNeverFinished;
            }
        }

        /// The provider also ran a shutdown the close had to wait for. One
        /// that stands aside for another holder answers at once and never
        /// says so.
        pub fn expectWaited() !void {
            try expectFinished();
            if (!waited) {
                std.log.err("the {s} provider's shutdown started nothing for the close to wait for", .{@tagName(tag)});
                return error.ShutdownStoodAside;
            }
        }
    };
}

/// The helpers that judge a return code through one proof's `expectOk`.
pub fn Glue(comptime expectOk: anytype) type {
    return struct {
        /// A consumed failure permits the next teardown. A retained handle still owns its dependencies.
        pub fn reportCleanup(label: []const u8, rc: i32) void {
            expectOk(rc) catch |err| std.log.err("{s}: {s}", .{ label, @errorName(err) });
            if (cs.ReleaseResult.fromRaw(rc).ownership == .retained) std.debug.panic("{s}: fixture still owns the handle", .{label});
        }

        /// Release a driver loop, reporting the driver's failure record and
        /// the cleanup verdict.
        pub fn releaseDriver(label: []const u8, loop: ?*cdrv.GlowcapDriverLoop) void {
            var failure = cdrv.GlowcapDriverFailure.init();
            const rc = cdrv.glowcap_driver_release(loop, &failure);
            reportDriverFailure(label, rc, failure);
            reportCleanup(label, rc);
        }

        /// Close a driver with CANCEL and step it until its lifecycle reads
        /// `closed_state`, the Host archive's `GLOWCAP_LIFECYCLE_CLOSED`,
        /// discarding the events the close produces. A provider that owes
        /// the close a shutdown record and never sends it fails here. The
        /// bound stays inside the proof's 30 second process deadline, so that
        /// failure is named.
        pub fn closeDriver(loop: ?*cdrv.GlowcapDriverLoop, closed_state: u32) !void {
            const cancel: cdrv.GlowcapCloseOptions = .{
                .abi_version = cdrv.GLOWCAP_CLOSE_OPTIONS_ABI_VERSION,
                .struct_size = @sizeOf(cdrv.GlowcapCloseOptions),
                .pending = cs.GLOWCAP_PENDING_CANCEL,
                .grace_mode = cdrv.GLOWCAP_CLOSE_GRACE_UNSPECIFIED,
                .grace_ms = 0,
            };
            try expectOk(cdrv.glowcap_driver_close(loop, &cancel));
            var rounds: usize = 0;
            while (rounds < 1_500) : (rounds += 1) {
                try expectStep(cdrv.glowcap_driver_step(loop, 10));
                var event: cdrv.GlowcapDriverEvent = undefined;
                while (cdrv.glowcap_driver_next_event(loop, &event) == cs.GLOWCAP_OK) {}
                var state: u32 = undefined;
                try expectOk(cdrv.glowcap_driver_lifecycle_state(loop, &state));
                if (state == closed_state) return;
            }
            return error.DriverNeverClosed;
        }

        /// A driver step that made progress or would block is not a failure.
        pub fn expectStep(rc: i32) !void {
            if (rc == cs.GLOWCAP_OK or rc == cs.GLOWCAP_ERR_WOULD_BLOCK) return;
            return expectOk(rc);
        }
    };
}
