//! The opt-in convenience drain for `libglowcap_host` (ADR-0022 fifth
//! amendment): `glowcap_host_pump_drain` runs the one-loop drain over
//! `glowcap_host_next_action` for the embedder, dispatching each action to a
//! `GlowcapHostPumpHooks` arm. The pull queue stays normative, and the drain
//! wraps it without replacing it. The Zig-facing loop helpers live in
//! `embedder_pump.zig`, and the C hook surface binds onto them.

const shared = @import("c_abi_shared");
const c = @import("mod.zig");
const instance = @import("instance.zig");
const host_error = @import("error.zig");
const embedder_pump = @import("embedder_pump.zig");

const GlowcapHost = c.GlowcapHost;
const GlowcapHostAction = c.GlowcapHostAction;
const GlowcapHostPumpArmFn = c.GlowcapHostPumpArmFn;
const GlowcapHostPumpHooks = c.GlowcapHostPumpHooks;

const GLOWCAP_OK = shared.GLOWCAP_OK;
const GLOWCAP_ERR_NULL_POINTER = shared.GLOWCAP_ERR_NULL_POINTER;
const GLOWCAP_ERR_INTERNAL = shared.GLOWCAP_ERR_INTERNAL;

/// Opt-in convenience drain over `glowcap_host_next_action` (ADR-0022 fifth
/// amendment). Still pops through the pull-queue internally. Does not replace
/// it. NULL `hooks` discards every action (rarely useful). `*out_acted` is 1
/// when any arm reported progress (optional). `*out_yielded` is 1 when the
/// finite Host scheduler requested another embedder turn (optional). Return to
/// the reactor before calling the drain again. Resuming work through the
/// underlying pop may synchronously invoke a `GlowcapHostBehavior` before an
/// action hook runs. Each registered behavior records its Host, because a
/// context installed around chosen calls misses the others. A pop that fails
/// ends the drain with that pop's code and last error, exactly as
/// `glowcap_host_next_action` reports them. Actions handed to hooks before it
/// stay handled. A hook that refuses ends the drain with its own code. Its
/// action goes first on retry unless a final pressure drain needs to put
/// relief before a dial. Neither failure is a session's, and
/// the drain is retried by the rule `glowcap_host_next_action` states. A hook
/// may call the verbs its action needs. A call to `glowcap_host_next_action`,
/// `glowcap_host_pump_drain`, or `glowcap_host_release` on the same Host
/// returns a refusal inside a hook.
pub fn glowcap_host_pump_drain(
    host: ?*GlowcapHost,
    hooks: ?*const GlowcapHostPumpHooks,
    out_acted: ?*u32,
    out_yielded: ?*u32,
) callconv(.c) i32 {
    shared.lastErrorClear();
    const inst = instance.instanceFrom(host) orelse {
        shared.setLastError("null host", .{});
        return GLOWCAP_ERR_NULL_POINTER;
    };
    if (!instance.embedderOwnsDrive(inst, "pump_drain")) return shared.GLOWCAP_ERR_INVALID_ARGUMENT;
    inst.core.claimOwner() catch |err| return host_error.errToCode(err);
    if (inst.pump_phase != .idle) {
        shared.setLastError("host: pump_drain refused inside one of its own hooks", .{});
        return shared.GLOWCAP_ERR_INVALID_ARGUMENT;
    }
    inst.pump_phase = .draining;
    defer inst.pump_phase = .idle;
    const Exec = struct {
        inst: *instance.Instance,
        hooks: ?*const GlowcapHostPumpHooks,
        err: i32 = GLOWCAP_OK,

        fn callArm(self: *@This(), arm: ?GlowcapHostPumpArmFn, h: ?*GlowcapHost, action: *const GlowcapHostAction) !bool {
            const hooks_ptr = self.hooks orelse return false;
            const cb = arm orelse return false;
            var progressed: u32 = 0;
            self.inst.pump_phase = .in_hook;
            defer self.inst.pump_phase = .draining;
            const rc = cb(hooks_ptr.ctx, h, action, &progressed);
            if (rc != GLOWCAP_OK) {
                // A non-OK arm published no external effect. Restore
                // the action before returning the hook's error.
                self.err = if (c.retryBorrowedAction(h)) rc else GLOWCAP_ERR_INTERNAL;
                return error.ArmFailed;
            }
            return progressed != 0;
        }
        pub fn flush(self: *@This(), h: ?*GlowcapHost, action: *const GlowcapHostAction) !bool {
            return self.callArm(if (self.hooks) |hk| hk.flush else null, h, action);
        }
        pub fn close(self: *@This(), h: ?*GlowcapHost, action: *const GlowcapHostAction) !bool {
            return self.callArm(if (self.hooks) |hk| hk.close else null, h, action);
        }
        pub fn needGiftId(self: *@This(), h: ?*GlowcapHost, action: *const GlowcapHostAction) !bool {
            return self.callArm(if (self.hooks) |hk| hk.need_gift_id else null, h, action);
        }
        pub fn complete(self: *@This(), h: ?*GlowcapHost, action: *const GlowcapHostAction) !bool {
            return self.callArm(if (self.hooks) |hk| hk.complete else null, h, action);
        }
        pub fn dial(self: *@This(), h: ?*GlowcapHost, action: *const GlowcapHostAction) !bool {
            return self.callArm(if (self.hooks) |hk| hk.dial else null, h, action);
        }
        pub fn refused(self: *@This(), code: i32) void {
            self.err = code;
        }
    };
    var exec = Exec{ .inst = inst, .hooks = hooks };
    const result = embedder_pump.drainHost(c, shared, host, &exec) catch {
        if (exec.err != GLOWCAP_OK) return exec.err;
        // Every other refusal recorded its code, so the action's kind had no arm.
        shared.setLastError("host: action of unknown kind", .{});
        return GLOWCAP_ERR_INTERNAL;
    };
    if (out_acted) |slot| slot.* = if (result.acted) 1 else 0;
    if (out_yielded) |slot| slot.* = if (result.yielded) 1 else 0;
    return GLOWCAP_OK;
}
