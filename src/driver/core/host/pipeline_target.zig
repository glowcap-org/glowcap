//! Private actors that keep the local side of an answer's handoffs: a forwarder
//! for a handoff at the root, a keeper for the ones inside data. The Port roots
//! the actor, its state retains the capabilities, and the answer retires the
//! binding.
const std = @import("std");
const engine = @import("engine");
const model = @import("model");
const host_mod = @import("../host.zig");
const hosting = @import("hosting.zig");
const args_mod = @import("args.zig");
const capability = @import("../capability.zig");
const values = @import("../value.zig");
const actors = @import("actors");

const Projection = engine.Node.PipelineProjection;

const Forwarder = struct {
    host: *host_mod.Host,
    target: capability.Ref,

    pub fn handle(self: *Forwarder, turn: *hosting.HostTurn, verb: ?[]const u8, args: args_mod.Args) !values.Value {
        defer turn.releaseArguments(args);
        return turn.forward(self.target, verb, try args.values());
    }

    /// On a queued or served turn the destination refuses through its own
    /// answer, so every error here is the forwarder's.
    pub fn refuses(_: anyerror) bool {
        return false;
    }

    pub fn deinit(self: *Forwarder, _: std.mem.Allocator) void {
        self.host.releaseCapabilityTerminalNested(self.target);
    }
};

/// The capabilities behind the handoffs nested in one answer's data. The
/// partner redeems each give at its home, so this side's own reading of the
/// answer needs them kept here. Nothing calls this actor.
const Keeper = struct {
    host: *host_mod.Host,
    kept: []capability.Ref,

    pub fn handle(_: *Keeper, turn: *hosting.HostTurn, _: ?[]const u8, args: args_mod.Args) !values.Value {
        defer turn.releaseArguments(args);
        return error.UncallableTarget;
    }

    pub fn deinit(self: *Keeper, _: std.mem.Allocator) void {
        self.release(self.kept.len);
    }

    fn release(self: *Keeper, count: usize) void {
        for (self.kept[0..count]) |ref| self.host.releaseCapabilityTerminalNested(ref);
        self.host.allocator.free(self.kept);
    }
};

pub fn prepare(ctx: ?*anyopaque, peer: engine.PeerHandle, gifts: []const Projection.Gift) engine.node_services.OutboundStagingError!Projection.Result {
    const host: *host_mod.Host = @ptrCast(@alignCast(ctx.?));
    const session = host.sessionForPeer(peer) orelse return error.PeerGone;
    return bind(host, session, peer, gifts) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.RouteNotLowerable,
    };
}

fn bind(host: *host_mod.Host, session: *host_mod.HostSession, peer: engine.PeerHandle, gifts: []const Projection.Gift) !Projection.Result {
    const actor = try if (gifts[0].slot == .root) spawnForwarder(host, peer, &gifts[0]) else spawnKeeper(host, peer, gifts);
    errdefer host.vat.discardFreshActor(actor);
    const near = try session.served.port.bindOwnedExport(&host.vat, actor);
    // The Port binding takes the only root; the constructor transfers its
    // spawn root so retirement can reclaim the actor and what it retains.
    host.vat.releaseActor(actor.local);
    return .{ .near = near, .target = actor.local };
}

// Vat.spawn adopts initial state even when it refuses.
fn spawnForwarder(host: *host_mod.Host, peer: engine.PeerHandle, gift: *const Projection.Gift) !actors.Ref {
    return host.vat.spawn(hosting.Hosting(Forwarder), .{ .inner = .{ .host = host, .target = try retainGift(host, peer, gift) } });
}

fn spawnKeeper(host: *host_mod.Host, peer: engine.PeerHandle, gifts: []const Projection.Gift) !actors.Ref {
    var keeper: Keeper = .{ .host = host, .kept = try host.allocator.alloc(capability.Ref, gifts.len) };
    for (gifts, keeper.kept, 0..) |*gift, *ref, index| {
        errdefer keeper.release(index);
        ref.* = try retainGift(host, peer, gift);
    }
    return host.vat.spawn(hosting.Hosting(Keeper), .{ .inner = keeper });
}

/// A lowering lease already has canonical custody. Raw Actors values use the
/// same canonical identity through a real home-owned local import pin.
fn retainGift(host: *host_mod.Host, peer: engine.PeerHandle, gift: *const Projection.Gift) !capability.Ref {
    const raw = gift.capability_lease orelse return @import("capabilities/route_hold.zig").retain(host, peer, gift.route_id);
    return host.capabilities.retainRef(host.capabilities.refFromRaw(raw));
}

/// The capability a projected answer root forwards to, or null when `stored`
/// has no forwarder because its root is no handoff this side made. Its
/// forwarder holds the retain, for as long as the answer holds `stored`.
pub fn destination(host: *host_mod.Host, session: *host_mod.HostSession, stored: *const engine.AnswerPayload) ?capability.Ref {
    const target = stored.pipeline_target orelse return null;
    const near = target.root() orelse return null;
    return exported(Forwarder, host, session, near).target;
}

/// The capability behind the give with `gift_id` in the data `stored` holds,
/// or null when this side put no such give there. The answer's keeper holds
/// the retain, for as long as the answer holds `stored`.
pub fn nested(host: *host_mod.Host, session: *host_mod.HostSession, stored: *const engine.AnswerPayload, gift_id: []const u8) ?capability.Ref {
    const target = stored.pipeline_target orelse return null;
    const found = std.sort.binarySearch(Give, target.nested, gift_id, orderGive) orelse return null;
    return exported(Keeper, host, session, target.near).kept[target.nested[found].index];
}

const Give = engine.AnswerPayload.PipelineGive;

fn orderGive(gift_id: []const u8, give: Give) std.math.Order {
    return std.mem.order(u8, gift_id, &give.id);
}

fn exported(comptime Behavior: type, host: *host_mod.Host, session: *host_mod.HostSession, near: model.NearRef) *const Behavior {
    const actor = session.served.refForExport(near.export_position.int()) orelse unreachable;
    return &host.vat.stateAs(hosting.Hosting(Behavior), actor.local).?.inner;
}
