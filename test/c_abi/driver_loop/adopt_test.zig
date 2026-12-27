//! Taking a byte-fed Host into the driver: only a quiescent Host transfers,
//! borrowed actions and byte-fed session state refuse, and a failed adoption
//! rolls runtime ownership back.

const std = @import("std");

const c = @import("c_abi");
const cd = @import("c_abi_host");
const cdrv = @import("c_abi_driver");
const glowcap = @import("glowcap");

const harness = @import("harness.zig");
const residents = @import("residents.zig");
const StreamAdoptionResident = @import("stream_adoption_resident.zig").StreamAdoptionResident;
const typed_resident = @import("typed_resident.zig");
const frame_cap = harness.frame_cap;
const sessionLimitOptions = harness.sessionLimitOptions;
const default_tcp_config = harness.default_tcp_config;
const driver_options_1s = harness.driver_options_1s;
const driver_options_10s = harness.driver_options_10s;
const driver_options_cap1 = harness.driver_options_cap1;
const close_cancel = harness.close_cancel;
const providerFailure = harness.providerFailure;
const drained = harness.drained;
const expectOk = harness.expectOk;
const expectStep = harness.expectStep;
const retainStaticProvider = harness.retainStaticProvider;
const releaseStaticProvider = harness.releaseStaticProvider;
const sameStaticProvider = harness.sameStaticProvider;
const providerProfile = harness.providerProfile;
const addMultiplexedProviderWithProfile = harness.addMultiplexedProviderWithProfile;
const addMultiplexedProvider = harness.addMultiplexedProvider;
const addStreamProvider = harness.addStreamProvider;
const openAccepted = harness.openAccepted;
const readListenerLocator = harness.readListenerLocator;
const expectLoopReadable = harness.expectLoopReadable;
const directAddresses = harness.directAddresses;
const callWithLocator = harness.callWithLocator;
const dialParts = harness.dialParts;
const dialLocator = harness.dialLocator;
const advertiseParts = harness.advertiseParts;
const hostSeed = harness.hostSeed;
const TestLoop = harness.TestLoop;
const installTcp = harness.installTcp;
const installRelay = harness.installRelay;
const newEmptyLoop = harness.newEmptyLoop;
const newLoop = harness.newLoop;
const newByteFedHost = harness.newByteFedHost;
const Drained = harness.Drained;
const serveBoth = harness.serveBoth;
const drainEvents = harness.drainEvents;
const awaitListenerReady = harness.awaitListenerReady;
const listenReady = harness.listenReady;
const noStreamConnectionFailure = residents.noStreamConnectionFailure;
const noMultiplexedConnectionFailure = residents.noMultiplexedConnectionFailure;
const injectedStreamConnectionFailure = residents.injectedStreamConnectionFailure;
const injectedMultiplexedConnectionFailure = residents.injectedMultiplexedConnectionFailure;
const InvalidMultiplexedResident = residents.InvalidMultiplexedResident;
const MalformedImmediateStream = residents.MalformedImmediateStream;
const AsyncFailureResident = residents.AsyncFailureResident;
const TypedResident = typed_resident.TypedResident;
const typedProvider = typed_resident.typedProvider;
const widgetBehavior = typed_resident.widgetBehavior;
const ReentrantSessionRelease = typed_resident.ReentrantSessionRelease;
const CallbackRetirement = typed_resident.CallbackRetirement;
const callbackRetirementBehavior = typed_resident.callbackRetirementBehavior;
const reentrantSessionReleaseBehavior = typed_resident.reentrantSessionReleaseBehavior;

test "a contextless Host keeps its queued dial when driver adoption is refused" {
    var host = try @import("../host/harness.zig").newHost(0x33);
    var sentinel: u8 = 0;
    const original: *cdrv.GlowcapDriverLoop = @ptrCast(&sentinel);
    var loop: ?*cdrv.GlowcapDriverLoop = original;
    var adopted = false;
    errdefer {
        const result = c.ReleaseResult.fromRaw(if (adopted) harness.releaseLoop(loop) else cd.glowcap_host_release(host));
        if (result.ownership == .retained) @panic("contextless Host retained at teardown");
    }

    const sturdyref = "ocapn://127.0.0.1%3A7999.tcp/s/d2lkZ2V0";
    var vow: u64 = 0;
    try expectOk(cd.glowcap_host_enliven(host, sturdyref, sturdyref.len, &vow));
    const rc = cdrv.glowcap_driver_take_host(host, &driver_options_1s, &loop);
    adopted = rc == c.GLOWCAP_OK;
    try std.testing.expectEqual(c.GLOWCAP_ERR_INVALID_ARGUMENT, rc);
    try std.testing.expectEqual(original, loop.?);
    var message: [128]u8 = undefined;
    const len = cdrv.glowcap_driver_last_error(&message, message.len);
    try std.testing.expect(len < message.len);
    try std.testing.expect(std.mem.find(u8, message[0..len], "glowcap_host_new_in") != null);
    var action: cd.GlowcapHostAction = undefined;
    try expectOk(cd.glowcap_host_next_action(host, &action));
    try std.testing.expectEqual(cd.GLOWCAP_HOST_ACTION_DIAL, action.kind);
    const released = cd.glowcap_host_release(host);
    if (c.ReleaseResult.fromRaw(released).ownership == .consumed) host = null;
    try expectOk(released);
}

const ForeignAdoption = struct {
    host: ?*cd.GlowcapHost,
    loop: ?*cdrv.GlowcapDriverLoop = null,
    code: i32 = c.GLOWCAP_OK,
    named_wrong_thread: bool = false,

    fn pump(self: *ForeignAdoption) void {
        self.code = cd.glowcap_host_pump_drain(self.host, null, null, null);
    }

    fn take(self: *ForeignAdoption) void {
        self.code = cdrv.glowcap_driver_take_host(self.host, &driver_options_1s, &self.loop);
        var text: [128]u8 = undefined;
        const len = cdrv.glowcap_driver_last_error(&text, text.len);
        self.named_wrong_thread = std.mem.find(u8, text[0..@min(len, text.len)], "WrongThread") != null;
    }
};

test "a Host one thread drives does not transfer to a driver on another" {
    var owned = try newByteFedHost(0x36, null);
    defer owned.deinit();
    var action: cd.GlowcapHostAction = undefined;
    try std.testing.expectEqual(c.GLOWCAP_ERR_WOULD_BLOCK, cd.glowcap_host_next_action(owned.host, &action));

    var foreign: ForeignAdoption = .{ .host = owned.host };
    {
        const posix = std.posix;
        var previous: posix.Sigaction = undefined;
        if (posix.Sigaction != void) {
            const sentinel: posix.Sigaction = .{
                .handler = .{ .handler = posix.SIG.IGN },
                .mask = posix.sigemptyset(),
                .flags = 0,
            };
            posix.sigaction(.IO, &sentinel, &previous);
        }
        defer if (posix.Sigaction != void) posix.sigaction(.IO, &previous, null);

        const thread = try std.Thread.spawn(.{}, ForeignAdoption.take, .{&foreign});
        thread.join();

        var invalid = driver_options_1s;
        invalid.busy_poll_ns = cdrv.GLOWCAP_DRIVER_MAX_BUSY_POLL_NS + 1;
        try std.testing.expectEqual(
            c.GLOWCAP_ERR_INVALID_ARGUMENT,
            cdrv.glowcap_driver_take_host(owned.host, &invalid, &owned.raw),
        );
        try std.testing.expect(owned.raw == null);

        if (posix.Sigaction != void) {
            var current: posix.Sigaction = undefined;
            posix.sigaction(.IO, null, &current);
            try std.testing.expectEqual(@intFromPtr(posix.SIG.IGN), @intFromPtr(current.handler.handler));
        }
    }
    try std.testing.expectEqual(c.GLOWCAP_ERR_INVALID_ARGUMENT, foreign.code);
    try std.testing.expect(foreign.named_wrong_thread);
    try std.testing.expect(foreign.loop == null);

    // The refusal moved nothing, so the driving thread still adopts.
    try expectOk(cdrv.glowcap_driver_take_host(owned.host, &driver_options_1s, &owned.raw));
}

test "a quiescent byte-fed Host transfers exclusively to the driver" {
    var owned = try newByteFedHost(0x31, null);
    defer owned.deinit();
    const host = owned.host;
    try expectOk(cd.glowcap_host_publish(host, "widget", 6, widgetBehavior, null, null));

    try expectOk(cdrv.glowcap_driver_take_host(host, &driver_options_1s, &owned.raw));
    const loop = owned.raw;
    try installTcp(loop);

    // A refused pump between steps cannot claim the driver's Host for
    // the thread that tried the old byte-fed API.
    try expectStep(cdrv.glowcap_driver_step(loop, 0));
    var foreign: ForeignAdoption = .{ .host = host };
    const thread = try std.Thread.spawn(.{}, ForeignAdoption.pump, .{&foreign});
    thread.join();
    try std.testing.expectEqual(c.GLOWCAP_ERR_INVALID_ARGUMENT, foreign.code);
    try expectStep(cdrv.glowcap_driver_step(loop, 0));

    // One runtime owns transport execution and terminal release. Neither a
    // second loop nor the old Host release path can acquire that authority.
    var second: ?*cdrv.GlowcapDriverLoop = null;
    try std.testing.expectEqual(
        c.GLOWCAP_ERR_INVALID_ARGUMENT,
        cdrv.glowcap_driver_take_host(host, &driver_options_1s, &second),
    );
    try std.testing.expect(second == null);
    try std.testing.expectEqual(c.GLOWCAP_ERR_INVALID_ARGUMENT, cd.glowcap_host_release(host));
    var limits = sessionLimitOptions(0, 17, 0, 0);
    try std.testing.expectEqual(
        c.GLOWCAP_ERR_INVALID_ARGUMENT,
        cd.glowcap_host_set_session_limits(host, &limits),
    );

    // Application state created before transfer remains on the same Host, and
    // transport lifecycle is immediately usable through the generic driver.
    const listener = try listenReady(loop, "tcp", "127.0.0.1:0");
    const locator = try readListenerLocator(loop, listener);
    defer glowcap.ocapn.model.freePeerLocator(std.testing.allocator, locator);
    try std.testing.expectEqualStrings("tcp", locator.transport);
}

test "an unborrowed Host dial transfers with the Host" {
    var owned = try newByteFedHost(0x35, null);
    defer owned.deinit();
    const host = owned.host;
    const sturdyref = "ocapn://127.0.0.1%3A7999.tcp/s/d2lkZ2V0";
    var vow: u64 = 0;
    try expectOk(cd.glowcap_host_enliven(host, sturdyref, sturdyref.len, &vow));
    try std.testing.expect(vow != 0);

    try expectOk(cdrv.glowcap_driver_take_host(host, &driver_options_1s, &owned.raw));

    // The driver owns the original queued action. The former byte-fed drain
    // cannot race it after the transaction commits.
    var action: cd.GlowcapHostAction = undefined;
    try std.testing.expectEqual(
        c.GLOWCAP_ERR_INVALID_ARGUMENT,
        cd.glowcap_host_next_action(host, &action),
    );
}

const AdoptInHook = struct {
    reported: i32 = 0,
    taken: i32 = 0,
    named_drain: bool = false,
    loop: ?*cdrv.GlowcapDriverLoop = null,
};

fn adoptFromDialArm(
    raw: ?*anyopaque,
    host: ?*cd.GlowcapHost,
    action: *const cd.GlowcapHostAction,
    out_progressed: ?*u32,
) callconv(.c) i32 {
    const ctx: *AdoptInHook = @ptrCast(@alignCast(raw.?));
    // Reporting the attempt retires the borrowed action, so only the running
    // drain still stands between this Host and the driver.
    ctx.reported = cd.glowcap_host_dial_failed(host, action.ticket, 0, @backingInt(c.RouteFailure.peer_unreachable), null, 0);
    ctx.taken = cdrv.glowcap_driver_take_host(host, &driver_options_1s, &ctx.loop);
    var message: [128]u8 = undefined;
    const len = cdrv.glowcap_driver_last_error(&message, message.len);
    ctx.named_drain = std.mem.find(u8, message[0..@min(len, message.len)], "pump_drain") != null;
    if (out_progressed) |progressed| progressed.* = 1;
    return c.GLOWCAP_OK;
}

test "a Host inside its own action drain does not transfer to the driver" {
    var owned = try newByteFedHost(0x3b, null);
    defer owned.deinit();
    const host = owned.host;
    const sturdyref = "ocapn://127.0.0.1%3A7999.tcp/s/d2lkZ2V0";
    var vow: u64 = 0;
    try expectOk(cd.glowcap_host_enliven(host, sturdyref, sturdyref.len, &vow));

    var ctx = AdoptInHook{};
    const hooks = cd.GlowcapHostPumpHooks{
        .ctx = &ctx,
        .flush = null,
        .close = null,
        .need_gift_id = null,
        .complete = null,
        .dial = adoptFromDialArm,
    };
    try expectOk(cd.glowcap_host_pump_drain(host, &hooks, null, null));
    owned.raw = ctx.loop;
    try expectOk(ctx.reported);
    try std.testing.expectEqual(c.GLOWCAP_ERR_INVALID_ARGUMENT, ctx.taken);
    try std.testing.expect(ctx.loop == null);
    try std.testing.expect(ctx.named_drain);
}

test "the creating Context drains its Host report after driver release" {
    var owned = try newEmptyLoop(0x37);
    defer owned.deinit();
    var host_id: u64 = 0;
    try expectOk(cd.glowcap_host_diagnostic_id(owned.host, &host_id));
    try std.testing.expect(host_id != 0);
    const operation = "observer.notify";
    const cause = "ObserverFailed";
    var report = std.mem.zeroes(c.GlowcapFailureReport);
    report.abi_version = c.GLOWCAP_FAILURE_EVENT_ABI_VERSION;
    report.struct_size = @sizeOf(c.GlowcapFailureReport);
    report.layer = c.GLOWCAP_FAILURE_LAYER_APPLICATION_OBSERVER;
    report.scope_kind = c.GLOWCAP_FAILURE_SCOPE_HOST;
    report.scope_id = host_id;
    report.primary_result = c.GLOWCAP_ERR_INTERNAL;
    report.operation = operation.ptr;
    report.operation_len = operation.len;
    report.primary_name = cause.ptr;
    report.primary_name_len = cause.len;
    try expectOk(c.glowcap_context_report_failure(owned.context, &report));

    var failure = cdrv.GlowcapDriverFailure.init();
    try expectOk(owned.release(&failure));
    var event: c.GlowcapFailureEvent = undefined;
    var payload: [128]u8 = undefined;
    var required: usize = 0;
    try expectOk(c.glowcap_context_next_failure(owned.context, &event, &payload, payload.len, &required));
    try std.testing.expectEqual(c.GLOWCAP_FAILURE_SCOPE_HOST, event.scope_kind);
    try std.testing.expectEqual(host_id, event.scope_id);
    try std.testing.expectEqual(c.GLOWCAP_ERR_INTERNAL, event.primary_result);
    try std.testing.expectEqualStrings(cause, event.primary_name.?[0..event.primary_name_len]);
    try std.testing.expectEqual(
        c.GLOWCAP_ERR_WOULD_BLOCK,
        c.glowcap_context_next_failure(owned.context, &event, &payload, payload.len, &required),
    );
}

test "borrowing a Host action prevents runtime transfer" {
    var owned = try newByteFedHost(0x36, null);
    defer owned.deinit();
    const host = owned.host;
    const sturdyref = "ocapn://127.0.0.1%3A7999.tcp/s/d2lkZ2V0";
    var vow: u64 = 0;
    try expectOk(cd.glowcap_host_enliven(host, sturdyref, sturdyref.len, &vow));

    var action: cd.GlowcapHostAction = undefined;
    try expectOk(cd.glowcap_host_next_action(host, &action));
    try std.testing.expectEqual(cd.GLOWCAP_HOST_ACTION_DIAL, action.kind);
    const ticket = action.ticket;
    const route_index = action.route_index;

    try std.testing.expectEqual(
        c.GLOWCAP_ERR_INVALID_ARGUMENT,
        cdrv.glowcap_driver_take_host(host, &driver_options_1s, &owned.raw),
    );
    try std.testing.expect(owned.raw == null);

    // Advancing the action borrow leaves the dial with its earlier executor.
    try std.testing.expectEqual(c.GLOWCAP_ERR_WOULD_BLOCK, cd.glowcap_host_next_action(host, &action));
    try std.testing.expectEqual(
        c.GLOWCAP_ERR_INVALID_ARGUMENT,
        cdrv.glowcap_driver_take_host(host, &driver_options_1s, &owned.raw),
    );
    try std.testing.expect(owned.raw == null);

    const reason = "connector retired";
    try expectOk(cd.glowcap_host_dial_failed(host, ticket, route_index, @backingInt(c.RouteFailure.peer_unreachable), reason, reason.len));
    try expectOk(cdrv.glowcap_driver_take_host(host, &driver_options_1s, &owned.raw));
}

test "failed Host adoption rolls runtime ownership back" {
    const CountingHost = @import("../../support/c_abi_counting_alloc.zig").CountingHost;
    var counting = CountingHost{};
    {
        const spec = counting.spec();
        var owned = try newByteFedHost(0x32, &spec);
        defer owned.deinit();
        const host = owned.host;
        errdefer {
            counting.fail_allocations = false;
            counting.allocations_before_failure = null;
        }
        counting.fail_allocations = true;
        try std.testing.expectEqual(
            c.GLOWCAP_ERR_INTERNAL,
            cdrv.glowcap_driver_take_host(host, &driver_options_1s, &owned.raw),
        );
        try std.testing.expect(owned.raw == null);
        counting.fail_allocations = false;

        // Let the loop allocation succeed, then fail its runtime scaffolding. The
        // rollback destructor must not cancel the borrowed core before returning
        // the C drive token.
        counting.allocations_before_failure = 1;
        try std.testing.expectEqual(
            c.GLOWCAP_ERR_INTERNAL,
            cdrv.glowcap_driver_take_host(host, &driver_options_1s, &owned.raw),
        );
        try std.testing.expect(owned.raw == null);
        counting.allocations_before_failure = null;

        var state: u32 = undefined;
        try expectOk(cd.glowcap_host_lifecycle_state(host, &state));
        try std.testing.expectEqual(cd.GLOWCAP_LIFECYCLE_ACTIVE, state);
        try expectOk(cd.glowcap_host_publish(host, "after-rollback", 14, widgetBehavior, null, null));
        try expectOk(owned.release(null));
    }
    try std.testing.expect(counting.balanced());
}

test "a closing byte-fed Host cannot transfer to a new driver" {
    var owned = try newByteFedHost(0x3b, null);
    defer owned.deinit();
    const host = owned.host;
    try expectOk(cd.glowcap_host_close(host, &close_cancel, 0));

    try std.testing.expectEqual(
        c.GLOWCAP_ERR_CLOSED,
        cdrv.glowcap_driver_take_host(host, &driver_options_1s, &owned.raw),
    );
    try std.testing.expect(owned.raw == null);

    // Failed Zig adoption returns the C drive token to the byte-fed owner.
    try expectOk(owned.release(null));
}

test "a Host with byte-fed session state cannot transfer runtimes" {
    var owned = try newByteFedHost(0x30, null);
    defer owned.deinit();
    const host = owned.host;
    try expectOk(cd.glowcap_host_ensure_advertised_locator(host, "tcp", 3));
    var session: ?*cd.GlowcapHostSession = null;
    try expectOk(openAccepted(host, "tcp", 3, &session));
    defer _ = cd.glowcap_host_session_release(session);

    try std.testing.expectEqual(
        c.GLOWCAP_ERR_INVALID_ARGUMENT,
        cdrv.glowcap_driver_take_host(host, &driver_options_1s, &owned.raw),
    );
    try std.testing.expect(owned.raw == null);
}

fn echoBehavior(_: ?*anyopaque, _: ?*cd.GlowcapHostTurn, _: ?[*]const u8, _: usize, args: ?[*]const c.GlowcapArgument, _: usize, reply: ?*c.GlowcapArgument) callconv(.c) i32 {
    reply.?.* = args.?[0];
    return c.GLOWCAP_OK;
}

test "a completion the loop cannot hand out under memory pressure stays queued and ends a drain already under way" {
    const c_args = @import("../../support/c_abi_args.zig");
    var counting = @import("../../support/c_abi_counting_alloc.zig").CountingHost{};
    const spec = counting.spec();
    var owned = try harness.newByteFedHost(0x6c, &spec);
    defer owned.deinit();
    try expectOk(cd.glowcap_host_publish(owned.host, "echo", 4, echoBehavior, null, null));
    const target: c.GlowcapReference = held: {
        var borrow = try cd.embedding.borrowForAttachment(owned.host);
        defer borrow.release();
        const host = borrow.core();
        break :held .{ .id = (try host.retainLocalCapability(host.publications.get(host.publication_secret, "echo").?.actor)).raw() };
    };
    try expectOk(cdrv.glowcap_driver_take_host(owned.host, &driver_options_1s, &owned.raw));
    const loop = owned.raw;

    // A scalar needs no scratch memory. The list behind it needs its items.
    const scalar = c_args.argInt(7);
    const fields = [_]c.GlowcapArgument{ c_args.argInt(1), c_args.argInt(2) };
    var list = c_args.argBase();
    list.kind = c.GLOWCAP_ARG_LIST;
    list.items = &fields;
    list.items_len = fields.len;
    var first: u64 = 0;
    var second: u64 = 0;
    try expectOk(cd.glowcap_host_send(owned.host, &target, "echo", 4, @ptrCast(&scalar), 1, &first));
    try expectOk(cd.glowcap_host_send(owned.host, &target, "echo", 4, @ptrCast(&list), 1, &second));
    try expectStep(cdrv.glowcap_driver_step(loop, 0));

    var event: cdrv.GlowcapDriverEvent = undefined;
    try expectOk(cdrv.glowcap_driver_next_event(loop, &event));
    try std.testing.expectEqual(first, event.action.ticket);

    // The drain has handed one event, so it ends here with nothing dropped.
    counting.fail_allocations = true;
    const ended = cdrv.glowcap_driver_next_event(loop, &event);
    // A drain that starts on the refused completion reports the pressure.
    const refused = cdrv.glowcap_driver_next_event(loop, &event);
    counting.fail_allocations = false;
    try std.testing.expectEqual(c.GLOWCAP_ERR_WOULD_BLOCK, ended);
    try std.testing.expectEqual(c.GLOWCAP_ERR_INTERNAL, refused);

    try expectOk(cdrv.glowcap_driver_next_event(loop, &event));
    try std.testing.expectEqual(cd.GLOWCAP_HOST_ACTION_SETTLE, event.action.kind);
    try std.testing.expectEqual(second, event.action.ticket);
    try std.testing.expectEqual(@as(usize, 2), event.action.value.items_len);
    try std.testing.expectEqual(c.GLOWCAP_ERR_WOULD_BLOCK, cdrv.glowcap_driver_next_event(loop, &event));
    try expectOk(cd.glowcap_host_vow_release(owned.host, first));
    try expectOk(cd.glowcap_host_vow_release(owned.host, second));
    try expectOk(cd.glowcap_host_ref_release(owned.host, &target, 1));
}
