//! Own readiness projection, one loop step, thread handoff, and wake.

const root = @import("../loop.zig");
const lifecycle = @import("lifecycle.zig");
const shared = @import("c_abi_shared");
const c = @import("../mod.zig");

const Internal = root.Internal;
const Instance = Internal.Instance;
const GLOWCAP_OK = shared.GLOWCAP_OK;
const GLOWCAP_ERR_NULL_POINTER = shared.GLOWCAP_ERR_NULL_POINTER;
const GLOWCAP_ERR_WOULD_BLOCK = shared.GLOWCAP_ERR_WOULD_BLOCK;
const instanceFrom = Internal.instanceFrom;
const errToCode = Internal.errToCode;
const events = @import("events.zig");
const reentrancyCode = events.reentrancyCode;
const failure_output = @import("../failure_output.zig");
const driver_error = @import("../error.zig");
const releaseRetiredListenerMetadata = lifecycle.releaseRetiredListenerMetadata;

/// The one descriptor to park on: readable while any wire, resident,
/// listener, mailbox, or wake has pending work. It exists from
/// `glowcap_driver_take_host` on, so this only reads it. Call
/// `glowcap_driver_step` whenever it reads ready. Owned by the loop. Never
/// close it.
pub export fn glowcap_driver_readiness_fd(raw: ?*c.GlowcapDriverLoop, out_fd: ?*i32) i32 {
    shared.lastErrorClear();
    const inst = instanceFrom(raw) orelse return GLOWCAP_ERR_NULL_POINTER;
    if (reentrancyCode(inst, "readiness_fd")) |code| return code;
    const slot = out_fd orelse return GLOWCAP_ERR_NULL_POINTER;
    const fd = inst.runtime.readinessDescriptor() catch |err| return errToCode(err);
    slot.* = fd;
    return GLOWCAP_OK;
}

// ── Step, wake, events ───────────────────────────────────────────────────────

/// One loop step: accept what the listener has ready, then pump, apply
/// cross-thread settles, service ready wires and
/// residents, drain host actions (flushes execute here. Completions queue as
/// events), and advance in-flight dial handshakes, direct and redeem alike.
/// Parks up to `timeout_ms` only when nothing is already pending. `-1` parks
/// until readiness, `0` never parks. Returns `GLOWCAP_OK` when immediate work
/// was observed or an event remains queued, and `GLOWCAP_ERR_WOULD_BLOCK` when
/// the loop is drained after that wait. Edge-triggered embedders therefore call
/// until WOULD_BLOCK before clearing readiness, or stop early and post
/// `glowcap_driver_wake` first. Drain
/// `glowcap_driver_next_event` after every call that returns OK. After
/// admission any other code names a latched failure. Subsequent steps and
/// consuming release report it, even when events remain queued.
///
/// A loop that failed ends no session by itself. Once `glowcap_driver_close` or
/// `glowcap_driver_session_close` is called, later steps repeat the failure while
/// they advance the close, and each session's SESSION_CLOSED carries the loop's
/// failure, or the session's own with the loop's behind it.
pub export fn glowcap_driver_step(raw: ?*c.GlowcapDriverLoop, timeout_ms: i32) i32 {
    shared.lastErrorClear();
    const inst = instanceFrom(raw) orelse return GLOWCAP_ERR_NULL_POINTER;
    if (reentrancyCode(inst, "step")) |code| return code;
    inst.stepping = true;
    defer inst.stepping = false;
    const progress = inst.runtime.stepEventLoop(timeout_ms, inst.events_head < inst.events.items.len) catch |err| switch (err) {
        error.LoopTerminal => return terminalCode(inst.runtime.operationFailure(err)),
        error.ReenteredHost, error.WrongThread => return errToCode(err),
    };
    // An individually closed listener retains its `.retired` C identity until
    // the caller retries listener_close after WOULD_BLOCK. Whole-loop close
    // has no such caller-owned retry and may release all projection metadata.
    if (inst.runtime.lifecyclePhase() != .active and inst.runtime.listenerOwnershipRetired() and
        !releaseRetiredListenerMetadata(inst))
    {
        inst.runtime.failProviderContract();
        return terminalCode(inst.runtime.operationFailure(error.ProviderContract));
    }
    if (progress == null and inst.events_head >= inst.events.items.len)
        return GLOWCAP_ERR_WOULD_BLOCK;
    return GLOWCAP_OK;
}

fn terminalCode(failure: @import("driver").OperationFailure) i32 {
    failure_output.setLastError("driver step", failure);
    return driver_error.terminalCode(failure.kind());
}

/// Release the calling thread's exclusive claim on the loop's host at a
/// quiescent boundary: call it after setup (`glowcap_host_publish` and the
/// like claim the host for the thread that ran them), before another thread
/// begins stepping. The next verb from any thread re-claims. This is a
/// sequential handover, never permission for concurrent access.
pub export fn glowcap_driver_detach_thread(raw: ?*c.GlowcapDriverLoop) i32 {
    shared.lastErrorClear();
    const inst = instanceFrom(raw) orelse return GLOWCAP_ERR_NULL_POINTER;
    if (reentrancyCode(inst, "detach_thread")) |code| return code;
    inst.runtime.detachThread() catch |err| return errToCode(err);
    return GLOWCAP_OK;
}

/// Make a parked loop return from its wait, from any thread. It is the one
/// cross-thread verb on this family. The wake channel exists from
/// `glowcap_driver_take_host` on, so a loop pointer may be shared with a
/// waking thread as soon as it is returned. The caller keeps the loop alive
/// until each wake returns and synchronizes every waking thread before
/// release. A refusal during release teardown neither extends the handle's
/// lifetime nor makes concurrent final destruction safe.
pub export fn glowcap_driver_wake(raw: ?*c.GlowcapDriverLoop) i32 {
    shared.lastErrorClear();
    const inst = instanceFrom(raw) orelse return GLOWCAP_ERR_NULL_POINTER;
    if (events.releaseRefusal(inst, "wake")) |code| return code;
    inst.runtime.wakeReadiness() catch |err| return errToCode(err);
    return GLOWCAP_OK;
}
