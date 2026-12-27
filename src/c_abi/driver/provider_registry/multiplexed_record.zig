//! What one drained readiness record from a C provider may say.

const net = @import("net");

const er = net.multiplexed_resident;

/// The contract a record's event bits break, or null. Accept, connect,
/// listen, and shutdown each name a subject of their own kind, so each
/// travels alone, and each needs the operation that claims it.
pub fn violation(events: u32, subject: u64, vtable: *const net.MultiplexedResident.VTable) ?[]const u8 {
    const mask = er.ev_readable | er.ev_writable | er.ev_closed |
        er.ev_accept | er.ev_connect | er.ev_listen | er.ev_shutdown;
    if (events == 0 or events & ~mask != 0) return "drain_ready returned an invalid event mask";
    if (shared(events, er.ev_accept)) return "drain_ready combined accept with a connection event";
    if (shared(events, er.ev_connect)) return "drain_ready combined connect with a connection event";
    if (shared(events, er.ev_listen)) return "drain_ready combined listen with another event";
    if (shared(events, er.ev_shutdown)) return "drain_ready combined shutdown with another event";
    if (events & er.ev_accept != 0 and vtable.listen == null) return "dial-only resident emitted an accept event";
    if (events & er.ev_listen != 0 and vtable.listen == null) return "non-listening resident emitted a listen event";
    if (events & er.ev_connect != 0 and vtable.dial == null and vtable.external_claim == null)
        return "resident emitted a connect event without a claim operation";
    if (events & er.ev_shutdown != 0 and vtable.shutdown == null) return "resident emitted a shutdown event without a shutdown operation";
    if (events & er.ev_shutdown != 0 and subject != 0) return "drain_ready gave a shutdown event a subject";
    return null;
}

fn shared(events: u32, bit: u32) bool {
    return events & bit != 0 and events != bit;
}
