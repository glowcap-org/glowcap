//! Shared host-action drain: one `while (takeAction) switch` over every arm,
//! with per-embedder behavior injected through a comptime executor.
//! `driver.HostRuntime` rides it and supplies only the arms that differ by
//! embedder. `need_gift_id` lives here so a new action kind is a compile
//! error in every embedder, not a silent miss in a hand-rolled copy.

const Host = @import("host.zig").Host;

/// Why an embedder-facing drain returned. A finite Host quantum
/// returns `.yielded` before asking the core for another slice. Explicitly
/// blocking fronts may continue immediately. Outbound pressure instead needs
/// transport progress. An unobserved gift failure retired the action without
/// an answer recipient. Report its cause and continue draining.
pub const DrainResult = union(enum) { drained, yielded, outbound_blocked, unobserved_gift_failure: anyerror };

/// Drain every queued `HostAction` through `exec`.
///
/// `io` must provide `randomSecure(buf: []u8) !void`, the entropy boundary
/// for gift-id draws. `exec` must provide:
/// - `flush(peer_handle: engine.PeerHandle) !void`
/// - `close(peer_handle: engine.PeerHandle) !void`
/// - `dial(d: HostAction.dial) !void` takes the ticket and route. Project its
///   view via `pendingDial`.
///   On failure it must have published no external connection, or must have
///   rolled that connection back before returning: the ticket is requeued.
/// - `cancelDial(d: HostAction.cancel_dial) !void` interrupts and joins the
///   external effect, then acknowledge it through `Host.dialCancelled`.
/// - optionally, `prepare(action: HostAction) !void` acquires adapter-owned
///   publication capacity while the action is still parked and unconsumed.
/// - `complete(action: HostAction) !void` owns `.settled` / `.failed` (adopt
///   them or call `host.freeAction`, since the skeleton does not free them)
pub fn drainActions(host: *Host, io: anytype, exec: anytype) !DrainResult {
    // A new pass is the pressure-yield boundary: the embedder ran its reactor
    // since the last one, so a resume pump refused in an earlier pass gets one fresh
    // bounded attempt (see `Host.resume_pump_refused`).
    host.resume_pump_refused = false;
    while (try host.peekAction()) |next| {
        // Entropy is the one fallible preparation this shared executor owns.
        // Draw it while the action is still parked; a transient source failure
        // must not consume the only ticket that can finish the handoff.
        var gift_id: [32]u8 = undefined;
        if (next == .need_gift_id) io.randomSecure(&gift_id) catch |err| {
            if (err != error.EntropyUnavailable) return err;
            switch (try host.giftIdFailed(next.need_gift_id.ticket)) {
                .unobserved => |cause| return .{ .unobserved_gift_failure = cause },
                .stale, .provided, .delivered => continue,
            }
        };
        if (@hasDecl(@TypeOf(exec), "prepare")) try exec.prepare(next);

        const action = (try host.takeAction()) orelse unreachable;
        switch (action) {
            .flush => |peer_handle| try exec.flush(peer_handle),
            .close => |peer_handle| try exec.close(peer_handle),
            inline .dial, .cancel_dial, .need_gift_id => |effect, tag| {
                // A handler can start more work before refusing this effect.
                // Reserve its return until the handler commits or rolls back.
                host.retry_slots += 1;
                defer host.retry_slots -= 1;
                errdefer {
                    if (tag == .dial) host.node.rollbackDialEffect(effect.ticket, effect.route_index);
                    host.actions.pushReserved(action);
                }
                switch (tag) {
                    .dial => try exec.dial(effect),
                    .cancel_dial => try exec.cancelDial(effect),
                    .need_gift_id => switch (try host.provideGiftId(effect.ticket, &gift_id)) {
                        .unobserved => |cause| return .{ .unobserved_gift_failure = cause },
                        .stale, .provided, .delivered => {},
                    },
                    else => unreachable,
                }
            },
            .settled, .failed => try exec.complete(action),
            // This is a scheduling boundary, not an I/O arm. Return before
            // asking the Host for another finite slice so a reactor-backed
            // embedder can give its other ready work a turn.
            .resume_work => return if (host.resume_pump_refused)
                .outbound_blocked
            else
                .yielded,
        }
    }
    return .drained;
}
