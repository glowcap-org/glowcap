//! The C behavior bridge: the foreign callback bound to one hosted object, the
//! allocation that hands the actor descriptor to a Vat or Host publication, and
//! the callback-context transfer preflight. Declares no `export fn`.

const std = @import("std");

const actors = @import("actors");
const driver_core = @import("driver_core");
const model = @import("model");
const shared = @import("c_abi_shared");

const c = @import("mod.zig");
const host_error = @import("error.zig");
const instance = @import("instance.zig");
const marshal = @import("marshal.zig");

/// Preflight a foreign callback-context transfer before the C bridge takes
/// ownership. The Host remains the admission authority. This early call only
/// preserves the ABI promise that a reentry refusal leaves `ctx` caller-owned.
pub fn preflightHostedTransfer(inst: *instance.Instance) ?i32 {
    inst.core.refuseReentry() catch |err| return host_error.errToCode(err);
    return null;
}

/// The C behavior bound to one hosted object. Allocated on the host's
/// allocator and freed by its own `freeThunk` when the actor's box drops
/// (Host release, or a failed construction after ownership transfers).
pub const HostedBehavior = struct {
    behavior: c.GlowcapHostBehavior,
    ctx: ?*anyopaque,
    free: ?c.GlowcapHostCtxFree,
    allocator: std.mem.Allocator,

    /// The vat calls this on each deliver. It marshals the message into C,
    /// invokes the consumer's callback with the turn, and materializes its
    /// reply into `turn.arena`. The reply's byte leaves are copied into the
    /// arena, or for a served turn lent from the consumer's storage (see
    /// `callAndReply`).
    pub fn handle(erased: *anyopaque, turn: *actors.Turn, msg: actors.Delivery) actors.HostedActor.Result {
        return .{ .returned = handleOwned(erased, turn, msg) catch |err| return .{ .refused = failure(err) } };
    }

    /// Only the callback's own refusal is the behavior's. Any other error
    /// is this bridge failing to carry arguments in or the reply out.
    fn failure(err: anyerror) actors.HostedActor.Failure {
        return if (err == error.ForeignBehaviorBroke) .behavior(err) else .adapter(err);
    }

    /// A deliver that session validation counted no reference or handoff in
    /// (`msg.reference_slots == 0`) projects its views straight onto the C
    /// arguments, one `GlowcapArgument` array per container in the turn arena,
    /// with no lift, no receipts, and no lease. A refusal on that route breaks
    /// this turn. Any other count, or none, is lifted through the ingress
    /// session first, so every capability arrives as one opaque id under one
    /// lift transaction, and that transaction's lease holds them until the
    /// reply is consumed.
    fn handleOwned(erased: *anyopaque, turn: *actors.Turn, msg: actors.Delivery) anyerror!model.Argument {
        const self: *HostedBehavior = @ptrCast(@alignCast(erased));
        const arena = turn.arena;
        var host_turn = try driver_core.HostTurn.fromActorTurn(turn);
        const session = host_turn.session orelse return error.OwningReplyRequired;
        const inst = instance.instOf(host_turn.host);
        if (msg.reference_slots == 0) {
            const c_args = try shared.viewsToC(arena, msg.args);
            return self.callAndReply(inst, session, turn, msg.verb, c_args);
        }
        const input = try inst.core.projectValues(session, arena, msg.args, &host_turn, projectCallbackArguments, driver_core.Host.LiftInput.ofTurn(turn));
        errdefer if (input.lease) |held| held.release();
        return self.callAndReply(inst, session, turn, msg.verb, input.args);
    }

    /// The callback receives one retain per argument leaf on both routes.
    /// Record a refusal before either route can inspect the reply.
    fn invoke(
        self: *HostedBehavior,
        turn: *actors.Turn,
        verb: ?[]const u8,
        c_args: []const shared.GlowcapArgument,
    ) error{ ForeignBehaviorBroke, ValueTooDeep }!?shared.GlowcapArgument {
        var reply = shared.zero_argument;
        const code = self.behavior(
            self.ctx,
            @ptrCast(turn),
            if (verb) |method| method.ptr else null,
            if (verb) |method| method.len else 0,
            if (c_args.len > 0) c_args.ptr else null,
            c_args.len,
            &reply,
        );
        if (code != shared.GLOWCAP_OK) {
            turn.refusal_code = code;
            return error.ForeignBehaviorBroke;
        }
        if (turn.forwarded) return null;
        // Opaque local frames copy their result. A wire reply nobody
        // receives is never converted, even if the binding hit its limit.
        if (turn.opaque_message == null and !turn.answerIsHeard()) return null;
        if (reply.kind == c.GLOWCAP_HOST_REPLY_TOO_DEEP) return error.ValueTooDeep;
        return reply;
    }

    /// Run the foreign callback over `c_args` and read its reply into the turn
    /// arena. Both argument routes end here. A turn that forwarded its answer
    /// reads nothing: the answer rides the forwarded vow and `out_reply` is
    /// ignored. A `.local` or `.eventual` turn hands the value to a caller
    /// that keeps it, so its leaves are copied.
    ///
    /// A `.served` turn lends the reply's byte leaves to the answer store's
    /// copy in `serve`'s `fulfillServed`. The consumer keeps that storage
    /// valid and unchanged until the library call that ran this callback
    /// returns or a behavior callback is entered again, whichever comes
    /// first. Nothing between the return and the copy runs a behavior or
    /// release callback: `TurnParticipant` forbids one in a commit,
    /// `ResolveInterceptor` forbids one for any value but a bare reference,
    /// which holds no bytes, and a C behavior stages no `become`, so the
    /// commit releases no state. The copy allocates, so a consumer's own
    /// allocator (`glowcap_context_new_with_allocator`) can run in that span.
    fn callAndReply(
        self: *HostedBehavior,
        inst: *instance.Instance,
        session: *driver_core.HostSession,
        turn: *actors.Turn,
        verb: ?[]const u8,
        c_args: []shared.GlowcapArgument,
    ) anyerror!model.Argument {
        const reply = try self.invoke(turn, verb, c_args) orelse return .{ .void = {} };
        return switch (turn.origin) {
            .served => try marshal.hostReplyFromC(inst, session, turn.arena, reply, false),
            .local, .eventual => try marshal.hostReplyFromC(inst, session, turn.arena, reply, true),
        };
    }

    /// The same foreign callback receives owning values on a trusted local
    /// turn. It has no session, and its reply is copied directly into the
    /// bounded owning result before the actor's frame can retire.
    pub fn handleOpaque(erased: *anyopaque, turn: *actors.Turn, msg: actors.OpaqueMessage) ?actors.HostedActor.Failure {
        handleOpaqueOwned(erased, turn, msg) catch |err| return failure(err);
        return null;
    }

    fn handleOpaqueOwned(erased: *anyopaque, turn: *actors.Turn, _: actors.OpaqueMessage) anyerror!void {
        const self: *HostedBehavior = @ptrCast(@alignCast(erased));
        var host_turn = try driver_core.HostTurn.fromActorTurn(turn);
        try host_turn.beginLocal();
        const inst = instance.instOf(host_turn.host);
        const input = try host_turn.localArguments();
        const input_values = try input.args.values();
        const c_args = marshal.valuesToC(turn.arena, input_values) catch |err| {
            // Observation custody transfers at callback entry. Projection
            // refusal must retract it independently of the queue keepers.
            host_turn.releaseValues(input_values);
            return err;
        };
        const reply = try self.invoke(turn, input.verb, c_args) orelse return;
        const value = try shared.valueFromCWith(driver_core.Value, error{}, inst, marshal.decodeHostCapability, turn.arena, reply, 0, false);
        try host_turn.prepareLocalReply(value);
    }

    /// The actor's box `free`: run the consumer's `free` on the foreign `ctx`,
    /// then free the bridge itself. Runs exactly once when the Host Vat drops
    /// the actor.
    pub fn freeThunk(erased: *anyopaque) void {
        const self: *HostedBehavior = @ptrCast(@alignCast(erased));
        if (self.free) |f| f(self.ctx);
        self.allocator.destroy(self);
    }
};

const CallbackArguments = struct {
    args: []shared.GlowcapArgument,
    lease: ?*driver_core.HostTurn.ArgumentLease,
};

/// Marshal and acquire reply custody inside the lift transaction, before any
/// observation reaches foreign code or a redeemed route is consumed.
fn projectCallbackArguments(turn: *driver_core.HostTurn, values: []const driver_core.Value) !CallbackArguments {
    const args = try marshal.valuesToC(turn.turn.arena, values);
    const lease = try turn.retainArguments(.fromValues(values, turn.turn.arena));
    return .{ .args = args, .lease = lease };
}

/// Allocate the C callback bridge and return the actor descriptor a Vat or
/// Host publication consumes. On allocation failure this owns the foreign
/// `ctx` contract and invokes `free`. After return, `HostedActor.free` does.
pub fn hostedBridge(
    alloc: std.mem.Allocator,
    behavior: c.GlowcapHostBehavior,
    ctx: ?*anyopaque,
    free: ?c.GlowcapHostCtxFree,
) !actors.HostedActor {
    const bridge = alloc.create(HostedBehavior) catch |e| {
        if (free) |f| f(ctx);
        return e;
    };
    bridge.* = .{ .behavior = behavior, .ctx = ctx, .free = free, .allocator = alloc };
    return .{ .ctx = bridge, .handle = HostedBehavior.handle, .handleOpaque = HostedBehavior.handleOpaque, .free = HostedBehavior.freeThunk };
}
