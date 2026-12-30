//! Withdraws the durable names of one derivation from the endpoint that issued
//! it. The issued capabilities, their grants and every descendant stay. Only
//! the issuer reaches the receipt, so no holder of a name can withdraw it.
const loam = @import("loam_core");
const records = @import("loam_access_records");
const hosting = @import("loam_hosting");
const driver = @import("driver_core");
const service = @import("service.zig");
const sharing = @import("sharing.zig");
const Step = @import("step.zig").Step;

pub const NameRetirement = struct {
    call: *hosting.Call,
    config: *service.Service,
    parent: *const records.EndpointRecord,
    sequence: u64,
    /// The rows a derivation's names are found through. The call owns their
    /// leases until it retires.
    leases: [Slot.count]?loam.Lease = @splat(null),
    pending: ?loam.Ticket = null,

    const Slot = struct {
        const receipt = 0;
        const control = 1;
        const use_name = 2;
        const control_name = 3;
        const count = 4;
    };
    const names = [_]usize{ Slot.use_name, Slot.control_name };

    pub fn init(call: *hosting.Call, config: *service.Service, parent: *const records.EndpointRecord, args: []const driver.Value) !NameRetirement {
        if (args.len != 1 or args[0] != .integer or args[0].integer < 1) return error.InvalidArguments;
        return .{ .call = call, .config = config, .parent = parent, .sequence = @intCast(args[0].integer) };
    }

    pub fn advance(self: *NameRetirement) !Step {
        const id = try self.parent.derivations.lookup(self.sequence) orelse return error.OperationOutOfOrder;
        if (try self.acquire(Slot.receipt, id)) |step| return step;
        const receipt = try records.DerivationRecord.decode(try self.view(Slot.receipt));
        if (try self.acquire(Slot.use_name, receipt.publication)) |step| return step;
        if (receipt.control) |control| {
            if (try self.acquire(Slot.control, control)) |step| return step;
            const endpoint = try sharing.liveEndpoint(try self.view(Slot.control));
            if (try self.acquire(Slot.control_name, endpoint.publication orelse return error.InvalidRecord)) |step| return step;
        }
        return .ready;
    }

    pub fn completeRead(self: *NameRetirement, ticket: loam.Ticket, result: loam.ReadResult) !void {
        self.pending = null;
        return self.store().completeRead(ticket, result);
    }

    pub fn deinit(self: *NameRetirement) void {
        for (self.leases) |lease| if (lease) |held| self.store().release(held) catch unreachable;
    }

    /// Answers whether a name was withdrawn. Names already withdrawn are left
    /// alone, so a repeated call writes nothing and answers false.
    pub fn invoke(self: *NameRetirement) !driver.Value {
        var changed = false;
        for (names) |slot| if (self.leases[slot] != null and (try self.view(slot)).rooted) {
            changed = true;
        };
        if (changed) self.call.transaction = .{ .context = self, .stage = stage };
        return .{ .boolean = changed };
    }

    fn stage(context: *anyopaque, target: *loam.Store) !void {
        const self: *NameRetirement = @ptrCast(@alignCast(context));
        if (target != self.store()) return error.ForeignStore;
        for (names) |slot| if (self.leases[slot]) |lease| {
            if ((try self.view(slot)).rooted) try hosting.publication.stageRetirement(self.call.attachment, lease);
        };
    }

    fn store(self: *NameRetirement) *loam.Store {
        return self.config.capabilities.store;
    }

    fn view(self: *NameRetirement, slot: usize) !loam.RecordView {
        return self.store().currentView(self.leases[slot].?);
    }

    fn acquire(self: *NameRetirement, slot: usize, id: loam.ObjectId) !?Step {
        if (self.leases[slot] != null) return null;
        switch (try hosting.Preparation.acquire(self.store(), id)) {
            .ready => |lease| self.leases[slot] = lease,
            .waiting => return .waiting,
            .read => |read| {
                self.pending = read.ticket;
                return .{ .read = read };
            },
        }
        return null;
    }
};
