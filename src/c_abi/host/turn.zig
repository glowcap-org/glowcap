//! The turn-time verbs for `libglowcap_host`: from inside a behavior
//! callback, forward this turn's call (`turn_forward`), eventual-send and
//! fire-and-forget on the turn's own session (`turn_send` / `turn_tell`),
//! spawn a fresh hosted object (`turn_spawn`), and break this turn's own
//! answer with a diagnostic (`turn_break`). These are legal only for the
//! `GlowcapHostTurn` the enclosing behavior callback received.

const driver_core = @import("driver_core");
const shared = @import("c_abi_shared");
const c = @import("mod.zig");
const host_error = @import("error.zig");
const hosted_behavior = @import("hosted_behavior.zig");
const instance = @import("instance.zig");
const marshal = @import("marshal.zig");

const turnFrom = instance.turnFrom;
const instOf = instance.instOf;
const errToCode = host_error.errToCode;
const valueMessageFromC = marshal.valueMessageFromC;
const steady_scratch_bytes = instance.steady_scratch_bytes;

const GlowcapHostTurn = c.GlowcapHostTurn;

const GLOWCAP_OK = shared.GLOWCAP_OK;
const GLOWCAP_ERR_NULL_POINTER = shared.GLOWCAP_ERR_NULL_POINTER;

/// Borrow the session that delivered this callback turn: the one whose Port
/// carried it, or the one an in-Host forwarder such as a Loam endpoint
/// continued across a local hop. Work the application itself originated
/// succeeds with a null session. The returned nonnull handle is Host-owned
/// and valid for the same lifetime as that session. The caller must not
/// release it. This is a projection of authority already held by the turn,
/// not a routing decision: replies and sends still follow the turn itself.
pub fn glowcap_host_turn_session(
    turn: ?*GlowcapHostTurn,
    out_session: ?*?*c.GlowcapHostSession,
) callconv(.c) i32 {
    shared.lastErrorClear();
    const t = turnFrom(turn) orelse return GLOWCAP_ERR_NULL_POINTER;
    const slot = out_session orelse return GLOWCAP_ERR_NULL_POINTER;
    const host_turn = driver_core.HostTurn.fromActorTurn(t) catch |err| return errToCode(err);
    host_turn.host.claimOwner() catch |err| return errToCode(err);
    slot.* = if (host_turn.deliveringSession()) |session| @ptrCast(session) else null;
    return GLOWCAP_OK;
}

/// Atomically defer this turn's answer onto a fresh resolver vow (ADR-0014).
/// `*out_resolver_id` receives the one-shot settle authority used by
/// glowcap_host_resolver_fulfill / _break. All rows and the forward listener
/// are reserved before publication, so refusal leaves no live resolver and no
/// forwarded effect. The behavior returns normally after success. Its return
/// value resolves nothing once the turn is deferred.
pub fn glowcap_host_turn_defer(
    turn: ?*GlowcapHostTurn,
    out_resolver_id: ?*u64,
) callconv(.c) i32 {
    shared.lastErrorClear();
    const t = turnFrom(turn) orelse return GLOWCAP_ERR_NULL_POINTER;
    const slot = out_resolver_id orelse return GLOWCAP_ERR_NULL_POINTER;
    var host_turn = driver_core.HostTurn.fromActorTurn(t) catch |err| return errToCode(err);
    slot.* = host_turn.deferAnswer() catch |err| return errToCode(err);
    return GLOWCAP_OK;
}

/// Write 1 to `*out_has_answer` when the call that runs this turn carries an
/// answer, or 0 for a tell. The turn is left as it was, so a behavior can
/// refuse a tell before it defers anything. A turn that has already deferred
/// or forwarded its answer still reports 1. Refusal zeros the output. A near
/// call, whose reply returns with the behavior, is refused as
/// glowcap_host_turn_defer refuses it.
pub fn glowcap_host_turn_has_answer(
    turn: ?*GlowcapHostTurn,
    out_has_answer: ?*u32,
) callconv(.c) i32 {
    shared.lastErrorClear();
    const slot = out_has_answer orelse return GLOWCAP_ERR_NULL_POINTER;
    slot.* = 0;
    const t = turnFrom(turn) orelse return GLOWCAP_ERR_NULL_POINTER;
    const host_turn = driver_core.HostTurn.fromActorTurn(t) catch |err| return errToCode(err);
    slot.* = @intFromBool(host_turn.hasAnswer() catch |err| return errToCode(err));
    return GLOWCAP_OK;
}

/// Defer an answered call. A tell succeeds with zero and creates no resolver.
/// Nonzero IDs carry the same one-shot authority as glowcap_host_turn_defer.
/// Refusal zeros the output and leaves the current turn unchanged.
pub fn glowcap_host_turn_defer_if_answer(
    turn: ?*GlowcapHostTurn,
    out_resolver_id: ?*u64,
) callconv(.c) i32 {
    shared.lastErrorClear();
    const slot = out_resolver_id orelse return GLOWCAP_ERR_NULL_POINTER;
    slot.* = 0;
    const t = turnFrom(turn) orelse return GLOWCAP_ERR_NULL_POINTER;
    var host_turn = driver_core.HostTurn.fromActorTurn(t) catch |err| return errToCode(err);
    slot.* = host_turn.deferAnswer() catch |err| {
        if (err == error.NoAnswer) return GLOWCAP_OK;
        return errToCode(err);
    };
    return GLOWCAP_OK;
}

/// From inside a behavior callback, forward this turn's call to `target` and
/// let this object's own answer settle on the forwarded result, the
/// caretaker/attenuator primitive. `target` is an opaque Host-scoped
/// capability. The Host resolves local and remote delivery itself (and refuses
/// stale or foreign-Host identities rather than reading them as wire names).
/// In an eventual or wire-served turn the real answer rides the forwarded vow,
/// `*out_reply` gets a void placeholder, and the vat ignores `*out_reply` after
/// you return: whatever it holds then neither fails the turn nor lowers a
/// reference. In a near-call turn `*out_reply` gets the target's real reply,
/// which the vat reads as this behavior's own. Pass your behavior's own
/// `out_reply` and return `GLOWCAP_OK`. The written reply is BORROWED, valid
/// until the next turn verb or drive on this host.
pub fn glowcap_host_turn_forward(
    turn: ?*GlowcapHostTurn,
    target: ?*const shared.GlowcapReference,
    verb: ?[*]const u8,
    verb_len: usize,
    args: ?[*]const shared.GlowcapArgument,
    args_len: usize,
    out_reply: ?*shared.GlowcapArgument,
) callconv(.c) i32 {
    shared.lastErrorClear();
    const slot = out_reply orelse return GLOWCAP_ERR_NULL_POINTER;
    var call = turnCall(turn, target, verb, verb_len, args, args_len) catch |err| return errToCode(err);
    const reply = call.host_turn.forward(call.target, call.msg.verb, call.msg.args) catch |err| return errToCode(err);
    _ = call.inst.turn_scratch.reset(.{ .retain_with_limit = steady_scratch_bytes });
    slot.* = marshal.valueToC(call.inst.turn_scratch.allocator(), reply) catch |err| return errToCode(err);
    return GLOWCAP_OK;
}

/// From inside a behavior callback, eventual-send to `target` and mint a host
/// vow for the answer. Trusted local callbacks use the target's actual local
/// or foreign home. Wire callbacks use their Session routing. Local public
/// vows settle through Host actions and support release, without a wire
/// pipeline or raw wire listener. Delivery commits with the enclosing turn.
pub fn glowcap_host_turn_send(
    turn: ?*GlowcapHostTurn,
    target: ?*const shared.GlowcapReference,
    verb: ?[*]const u8,
    verb_len: usize,
    args: ?[*]const shared.GlowcapArgument,
    args_len: usize,
    out_vow: ?*u64,
) callconv(.c) i32 {
    shared.lastErrorClear();
    const slot = out_vow orelse return GLOWCAP_ERR_NULL_POINTER;
    var call = turnCall(turn, target, verb, verb_len, args, args_len) catch |err| return errToCode(err);
    slot.* = call.host_turn.send(call.target, call.msg.verb, call.msg.args) catch |err| return errToCode(err);
    return GLOWCAP_OK;
}

/// From inside a behavior callback, fire-and-forget eventual-send:
/// `glowcap_host_turn_send` with no answer and no vow.
pub fn glowcap_host_turn_tell(
    turn: ?*GlowcapHostTurn,
    target: ?*const shared.GlowcapReference,
    verb: ?[*]const u8,
    verb_len: usize,
    args: ?[*]const shared.GlowcapArgument,
    args_len: usize,
) callconv(.c) i32 {
    shared.lastErrorClear();
    var call = turnCall(turn, target, verb, verb_len, args, args_len) catch |err| return errToCode(err);
    call.host_turn.tell(call.target, call.msg.verb, call.msg.args) catch |err| return errToCode(err);
    return GLOWCAP_OK;
}

/// What every turn-time message verb resolves before it acts: the Host turn
/// behind the handle, its instance, the target capability, and the decoded
/// message. A null handle or target is `NullPointer`.
const TurnCall = struct {
    host_turn: driver_core.HostTurn,
    inst: *instance.Instance,
    target: driver_core.Capability,
    msg: marshal.ValueMessage,
};

fn turnCall(
    turn: ?*GlowcapHostTurn,
    target: ?*const shared.GlowcapReference,
    verb: ?[*]const u8,
    verb_len: usize,
    args: ?[*]const shared.GlowcapArgument,
    args_len: usize,
) !TurnCall {
    const t = turnFrom(turn) orelse return error.NullPointer;
    const target_ptr = target orelse return error.NullPointer;
    const host_turn = try driver_core.HostTurn.fromActorTurn(t);
    const inst = instOf(host_turn.host);
    const msg = try valueMessageFromC(inst, verb, verb_len, args, args_len);
    return .{ .host_turn = host_turn, .inst = inst, .target = inst.core.capabilityFromRaw(target_ptr.id), .msg = msg };
}

/// From inside a behavior callback, spawn a hosted object in the Host Vat and
/// create its first projection on the Port that delivered this turn. This is
/// how a served factory mints the capability it replies with (a task board's
/// `create`, a caretaker wrapping a target), the turn-time form of
/// `glowcap_host_session_spawn`, with the same reference and `free` contract.
pub fn glowcap_host_turn_spawn(
    turn: ?*GlowcapHostTurn,
    behavior: ?c.GlowcapHostBehavior,
    ctx: ?*anyopaque,
    free: ?c.GlowcapHostCtxFree,
    out_ref: ?*shared.GlowcapReference,
) callconv(.c) i32 {
    shared.lastErrorClear();
    const t = turnFrom(turn) orelse return GLOWCAP_ERR_NULL_POINTER;
    const b = behavior orelse return GLOWCAP_ERR_NULL_POINTER;
    const slot = out_ref orelse return GLOWCAP_ERR_NULL_POINTER;
    var host_turn = driver_core.HostTurn.fromActorTurn(t) catch |err| return errToCode(err);
    const inst = instOf(host_turn.host);
    const hosted = hosted_behavior.hostedBridge(inst.allocator, b, ctx, free) catch |err| return errToCode(err);
    const reference = host_turn.spawnHosted(hosted) catch |err| return errToCode(err);
    slot.* = .{ .id = reference.raw() };
    return GLOWCAP_OK;
}

/// From inside a behavior callback, break this turn's own answer with
/// `message`, how a behavior refuses with a diagnostic, since a non-OK
/// return settles the answer broken with only a generic reason. A wire answer
/// breaks inside this call. A local eventual answer breaks when the turn
/// unwinds. A tell has no answer, so the Host's Context keeps the message for
/// `glowcap_context_next_failure`. Leave `out_reply` untouched and return
/// `GLOWCAP_OK` from the behavior, whose return value then resolves nothing.
/// This verb takes no code. A behavior that returns a non-OK code after it
/// keeps `message`, drops the sends its turn made, and gives a tell's record
/// that code. `message` is borrowed and copied.
pub fn glowcap_host_turn_break(turn: ?*GlowcapHostTurn, message: ?[*]const u8, message_len: usize) callconv(.c) i32 {
    shared.lastErrorClear();
    const t = turnFrom(turn) orelse return GLOWCAP_ERR_NULL_POINTER;
    const msg = shared.sliceFromC(message, message_len) catch |err| return shared.marshalErrorToCode(err);
    const host_turn = driver_core.HostTurn.fromActorTurn(t) catch |err| return errToCode(err);
    host_turn.breakWith(msg) catch |err| return errToCode(err);
    return GLOWCAP_OK;
}
