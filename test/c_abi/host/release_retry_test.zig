//! `glowcap_host_ref_release` states which refusals of a release clear with
//! time. A binding keeps an occurrence for those two codes and drops it for
//! every other, so an error the core retries (`host/pump.retriesLater`) with
//! another code would leak what it names, and a final error with one of the
//! two would be retried forever.

const std = @import("std");
const c = @import("c_abi");
const cd = @import("c_abi_host");
const core = @import("glowcap").driver.core;

/// Final errors that share a retry code and that no release raises. A release
/// issues no capability id and adds no proxy recipient: those two are in its
/// type because a GC message is sent through the engine's one send. A session
/// is released only outside a turn, where no ingress is busy.
const unraised = [_]anyerror{ error.CapabilitySpaceExhausted, error.ProxyRecipientCapExceeded, error.IngressBusy };

/// Check each error `release` can return, and count the ones that clear.
fn expectRetryCodes(comptime release: anytype) !usize {
    const Refusal = @typeInfo(@typeInfo(@TypeOf(release)).@"fn".return_type.?).error_union.error_set;
    const names = @typeInfo(Refusal).error_set.error_names.?;
    var retried: usize = 0;
    inline for (names) |name| {
        const err = @field(Refusal, name);
        const code = cd.testing.error_projection.fromError(err);
        const clears = code == c.GLOWCAP_ERR_INTERNAL or code == c.GLOWCAP_ERR_WOULD_BLOCK;
        const retries = core.testing.retriesLater(err);
        errdefer std.debug.print("{s}: code {d}, retries {}\n", .{ name, code, retries });
        if (std.mem.findScalar(anyerror, &unraised, err) == null)
            try std.testing.expectEqual(retries, clears);
        retried += @intFromBool(retries);
    }
    return retried;
}

test "a refused release has a retry code exactly when the core retries its error" {
    try std.testing.expectEqual(@as(usize, 2), try expectRetryCodes(core.Host.releaseCapability));
    try std.testing.expectEqual(@as(usize, 2), try expectRetryCodes(core.Host.vowRelease));
    // A session's release takes no memory and sends nothing.
    try std.testing.expectEqual(@as(usize, 0), try expectRetryCodes(core.Host.releaseSession));
}
