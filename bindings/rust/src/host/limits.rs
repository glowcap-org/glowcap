//! Session defaults, ingress bounds and the Host's memory budget.

use super::{Host, check_host, ffi};
use crate::{Error, Result, sys};

/// Where a [`Host`] stands against its memory limit ([`Host::memory_standing`]).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct MemoryStanding {
	/// The Host holds calls that start new work and refuses new sessions.
	pub refusing: bool,
	/// Sessions that wait for memory now, with input to read or output to send.
	pub sessions_held: u32,
	/// Sessions refused as they opened, since the Host began.
	pub sessions_refused: u64,
	/// Sessions ended to give memory back, since the Host began.
	pub sessions_ended: u64,
}

/// The bytes that `percent` hundredths of this machine's memory is. On Linux
/// a control group limit smaller than the machine counts in its place, so a
/// container reads its own limit. Pass the result to
/// [`Host::set_memory_limit`] once, when the Host starts. A store's record
/// cache and what the application allocates are outside a Host's count, so
/// choose a share that leaves them room. `None` means this system does not
/// say how much memory it has.
pub fn machine_memory_share(percent: u32) -> Result<Option<u64>> {
	let mut bytes = 0;
	// SAFETY: the percent is an integer passed by value, and the out-parameter is a local the callee writes.
	let code = unsafe { ffi::glowcap_host_machine_memory_share(percent, &mut bytes) };
	if code == crate::sys::ERR_NOT_FOUND {
		return Ok(None);
	}
	check_host(code)?;
	Ok(Some(bytes))
}

/// Selective overrides copied into sessions minted after the call. Zero fields
/// preserve the Host's current value. The durable sent-answer budget remains
/// separate from transient outbound flow pressure.
#[derive(Debug, Clone, Copy, Default)]
pub struct SessionLimitOptions {
	pub max_frame_bytes: usize,
	pub queue_cap: usize,
	pub outbound_high_water_bytes: usize,
	pub max_retained_sent_answer_bytes: u32,
	/// Host-wide cap on live sessions.
	pub max_sessions: usize,
}

impl Host {
	/// Apply selective limits to peers minted after this call.
	pub fn set_session_limits(&self, options: SessionLimitOptions) -> Result<()> {
		self.shared.guard_handle()?;
		let raw = ffi::GlowcapSessionLimitOptions {
			abi_version: sys::SESSION_LIMIT_OPTIONS_ABI_VERSION,
			struct_size: core::mem::size_of::<ffi::GlowcapSessionLimitOptions>(),
			max_frame_bytes: options.max_frame_bytes,
			queue_cap: options.queue_cap,
			outbound_high_water_bytes: options.outbound_high_water_bytes,
			max_retained_sent_answer_bytes: usize::try_from(options.max_retained_sent_answer_bytes)
				.expect("u32 always fits usize on supported targets"),
			max_sessions: options.max_sessions,
		};
		// SAFETY: the guard checked the Host handle. The call borrows the local options.
		check_host(unsafe { ffi::glowcap_host_set_session_limits(self.shared.raw(), &raw) })
	}

	/// Set per-ingress queue bounds before any session or eventual send. Byte
	/// limits include message spines and queue rows, and allocate no eager payload.
	pub fn set_ingress_limits(
		&self,
		max_pending_turns: u32,
		max_pending_bytes: u32,
		max_chunk_bytes: u32,
	) -> Result<()> {
		self.shared.guard_handle()?;
		// SAFETY: `self.shared.raw()` is the `GlowcapHost` handle owned by this Host's `HostShared`, released only when
		// the Host closes, and `guard_handle` above proved it non-null; the remaining arguments are integers passed by
		// value.
		check_host(unsafe {
			ffi::glowcap_host_set_ingress_limits(
				self.shared.raw(),
				max_pending_turns,
				max_pending_bytes,
				max_chunk_bytes,
			)
		})
	}

	/// Limit the memory this Host allocates, or remove the limit with `None`.
	/// The limit must cover current use and leave room to process releases.
	/// Near the limit, new calls wait while earlier releases and answers get
	/// through. If a read or sealed write still needs memory after the wait,
	/// the Host can close one session. It weighs memory held, stalled
	/// output and the work a close would interrupt.
	pub fn set_memory_limit(&self, limit_bytes: Option<core::num::NonZeroU64>) -> Result<()> {
		self.shared.guard_handle()?;
		let limit = limit_bytes.map_or(0, core::num::NonZeroU64::get);
		// SAFETY: `self.shared.raw()` is the `GlowcapHost` handle owned by this Host's `HostShared`, released only when
		// the Host closes, and `guard_handle` above proved it non-null; the limit is an integer passed by value.
		check_host(unsafe { ffi::glowcap_host_set_memory_limit(self.shared.raw(), limit) })?;
		// Room is progress for input the Host held, and no caller waits on it.
		self.shared.kick_committed();
		Ok(())
	}

	/// Set how long a partner's input may stay refused for memory before the
	/// Host can close a session. The default is five
	/// seconds. A long wait keeps every session and serves calls late. A
	/// short one ends a session sooner, so the others are served sooner. A
	/// wait of zero, or one that is not a whole number of milliseconds, is
	/// refused. A change applies to input that already waits.
	pub fn set_memory_patience(&self, patience: core::time::Duration) -> Result<()> {
		self.shared.guard_handle()?;
		let whole = patience.subsec_nanos().is_multiple_of(1_000_000);
		let patience_ms = u32::try_from(patience.as_millis())
			.ok()
			.filter(|_| whole)
			.ok_or_else(|| {
				Error::with_detail(
					sys::ERR_INVALID_ARGUMENT,
					"memory patience is a positive whole number of milliseconds that fits u32".to_string(),
				)
			})?;
		// SAFETY: `self.shared.raw()` is the live `GlowcapHost` handle `guard_handle` proved non-null; the wait is an
		// integer passed by value.
		check_host(unsafe { ffi::glowcap_host_set_memory_patience(self.shared.raw(), patience_ms) })?;
		self.shared.measure_memory_wait();
		Ok(())
	}

	/// Set how many bytes a session may hold and still have its new calls
	/// read while the Host refuses new work for memory. Such a call is read
	/// when it and a reply as large as a frame fit below the room the Host
	/// keeps for work that frees memory, so one session that fills the Host
	/// does not make a quiet one wait. Input a session has waiting does not
	/// count. The default of zero gives no session that room.
	pub fn set_memory_session_floor(&self, floor_bytes: u32) -> Result<()> {
		self.shared.guard_handle()?;
		// SAFETY: the guard above proved the Host handle is live; the other argument is an
		// integer passed by value.
		check_host(unsafe { ffi::glowcap_host_set_memory_session_floor(self.shared.raw(), floor_bytes) })?;
		// A higher floor is progress for input the Host held, and no caller waits on it.
		self.shared.kick_committed();
		Ok(())
	}

	/// The bytes this Host and its sessions hold now.
	pub fn memory_allocated(&self) -> Result<u64> {
		Ok(self.memory()?.0)
	}

	/// This Host's memory limit, or `None` when it has none.
	pub fn memory_limit(&self) -> Result<Option<core::num::NonZeroU64>> {
		Ok(core::num::NonZeroU64::new(self.memory()?.1))
	}

	/// The least limit [`Host::set_memory_limit`] takes now: what the Host
	/// has allocated, and no less than the room its largest frame needs.
	pub fn least_memory_limit(&self) -> Result<u64> {
		Ok(self.memory()?.2)
	}

	/// Where this Host stands against its memory limit. glowcap logs none of
	/// it, so an application reads it to show or record.
	pub fn memory_standing(&self) -> Result<MemoryStanding> {
		self.shared.guard_handle()?;
		let (mut refusing, mut sessions_held, mut sessions_refused, mut sessions_ended) = (0, 0, 0, 0);
		// SAFETY: `self.shared.raw()` is the live `GlowcapHost` handle `guard_handle` proved non-null, and each
		// out-parameter is a local the callee writes.
		check_host(unsafe {
			ffi::glowcap_host_memory_standing(
				self.shared.raw(),
				&mut refusing,
				&mut sessions_held,
				&mut sessions_refused,
				&mut sessions_ended,
			)
		})?;
		Ok(MemoryStanding {
			refusing: refusing != 0,
			sessions_held,
			sessions_refused,
			sessions_ended,
		})
	}

	fn memory(&self) -> Result<(u64, u64, u64)> {
		self.shared.guard_handle()?;
		let (mut allocated, mut limit, mut least) = (0, 0, 0);
		// SAFETY: `self.shared.raw()` is the live `GlowcapHost` handle `guard_handle` proved non-null, and the
		// out-parameters are locals the callee writes.
		check_host(unsafe { ffi::glowcap_host_memory(self.shared.raw(), &mut allocated, &mut limit, &mut least) })?;
		Ok((allocated, limit, least))
	}
}
