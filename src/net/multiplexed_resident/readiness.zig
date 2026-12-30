//! Readiness vocabulary for multiplexed residents.
//!
//! A resident reports readiness through one pollable descriptor and drains
//! stable records into caller-owned storage. These names describe that edge
//! between the resident and the runtime. They own no connection state.

/// `try_read` and `try_write` return this when the operation cannot make
/// progress without blocking. Distinct from 0 (clean end of stream on read. A
/// full window's zero-byte write) and -1 (a dead connection). The iroh
/// sidecar's `GLOWCAP_IROH_WOULD_BLOCK` is the same value, so its trampolines
/// pass results through unchanged.
pub const would_block: isize = -2;

pub const ContractError = error{ProviderContract};

/// Readiness bits in `ReadyEvent.events`. One drained record may carry
/// several at once.
pub const ev_readable: u32 = 1;
pub const ev_writable: u32 = 2;
/// The connection ended. A provider reports two readings. With `ev_readable`,
/// the partner ended the stream and buffered input remains to read: the read
/// that follows that input ends the stream whether it answers `0` or
/// `would_block`. Alone, a fault, and the retirement signal after a local
/// close: the runtime closes the connection at once.
pub const ev_closed: u32 = 4;
pub const ev_accept: u32 = 8;
pub const ev_connect: u32 = 16;
pub const ev_listen: u32 = 32;
/// The resident finished the shutdown its `shutdown` verb answered `pending`
/// for. The record names the resident itself, so its subject is zero.
pub const ev_shutdown: u32 = 64;
/// A send failed after the resident accepted its bytes. The owner may
/// have no more output to try. It can still read the partner's abort.
pub const ev_write_failed: u32 = 128;

/// One drained readiness record. `subject` is the connection id for
/// connection events, the caller's request id for `ev_connect`, and the
/// driver-minted listener route id for `ev_listen` / `ev_accept`, and zero
/// for `ev_shutdown`.
/// Provider-owned connection ids are stable and never reused for the resident's
/// lifetime. Request and listener ids belong to the caller's namespace within
/// this runtime.
pub const ReadyEvent = struct {
    subject: usize,
    events: u32,
};
