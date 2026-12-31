//! Public Host construction, identity, limits, and session lookup surface.

use super::*;
use crate::{CaptpVersion, Session};
/// The CapTP Host: one identity, one actor graph, one routing and redeem
/// authority, shared by every session minted against it. Owns `engine.Node`
/// (router half of Goblins mycapn, while Host carries the product role: ADR-0011).
/// The cross-session machinery lives in the Zig core behind `libglowcap_host`.
/// This is the host-idiom residue over it: the session registry,
/// the vow table, the action drain that performs the I/O the host asks for
/// (dial, flush, settle, entropy), and the iroh redeem posture. Cloning shares
/// the same Host. The FFI host is released when the last clone (and last
/// session) drops.
#[derive(Clone)]
pub struct Host {
	pub(super) shared: Rc<HostShared>,
}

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

/// Identity authority for a listening Host.
///
/// A seed restores the Host's durable identity without retaining an existing
/// session directory. Supplying a [`Host`] shares both its identity and its
/// live publications, sessions, and handoff router.
#[derive(Clone, Default)]
pub enum ListenerIdentity {
	#[default]
	Fresh,
	Seed([u8; 32]),
	Host(Host),
}

#[cfg(any(
	feature = "tcp",
	feature = "iroh",
	feature = "onion",
	feature = "relay",
	feature = "webrtc"
))]
impl ListenerIdentity {
	pub(crate) fn into_host(self) -> Result<Host> {
		match self {
			Self::Fresh => Host::with_options(HostOptions::default()),
			Self::Seed(seed) => Host::from_seed(seed),
			Self::Host(host) => Ok(host),
		}
	}
}

/// Construction knobs for [`Host`]. Codec, CapTP profile, feature offer, and
/// local-turn budget are mint-time. Each session settles version and codec with
/// its partner, falling back to v1.0/Syrup when needed, and runs only the
/// intersection of the two offered feature sets. Selective session limits stay
/// on [`Host::set_session_limits`] (ADR-0008).
#[derive(Debug, Clone, Copy, Default)]
pub struct HostOptions {
	pub codec: Codec,
	/// The CapTP profile this Host prefers. See
	/// [`CaptpVersion`](crate::CaptpVersion).
	pub captp_version: crate::CaptpVersion,
	/// Optional CapTP features this Host advertises.
	pub features: crate::FeatureSet,
	/// Caps local-turn amplification per session (ADR-0018).
	/// `LOCAL_TURN_BUDGET_DEFAULT` applies the Host's finite default,
	/// `LOCAL_TURN_BUDGET_UNBOUNDED` turns the cap off, and any other value is
	/// the cap.
	pub local_turn_budget: u32,
}

// The derived `Default` leaves `local_turn_budget` at zero, which must be the Host's default-budget value.
const _: () = assert!(crate::LOCAL_TURN_BUDGET_DEFAULT == 0);

impl HostOptions {
	/// Select one core-authored coherent codec/version pair.
	pub fn with_profile(profile: crate::HostProfile) -> Self {
		Self {
			codec: profile.codec(),
			captp_version: profile.captp_version(),
			..Self::default()
		}
	}

	pub fn with_codec(codec: Codec) -> Self {
		Self {
			codec,
			..Self::default()
		}
	}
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
	/// Close every session this host holds, then release the FFI Host and its
	/// hosted callbacks. Every clone becomes closed. When called by a hosted
	/// behavior, teardown is parked until that callback returns.
	///
	/// Closing a [`Session`](crate::Session) closes that one connection and
	/// nothing else, so this is how an application that shares one host across
	/// several sessions tears the whole thing down. The returned future is the
	/// completion barrier for Host-owned work and FFI state.
	///
	/// A close that cannot start its Tokio task can already have stopped new
	/// admissions. Retry `close` on a running `LocalSet` with time enabled to
	/// finish releasing the Host.
	pub async fn close(&self, pending: PendingWork) -> Result<()> {
		crate::finalizer::drain();
		self.shared.close_host(pending)?;
		self.shared.wait_closed().await
	}

	#[cfg(test)]
	pub(crate) fn request_close(&self) {
		let _ = self.shared.close_host(PendingWork::Cancel);
	}

	// Test convenience over the fallible public constructor. Production callers
	// always receive initialization and entropy failures through `Result`.
	#[cfg(test)]
	pub(crate) fn new_host() -> Host {
		Host::with_options(HostOptions::default()).expect("test Host initialization")
	}

	/// A fresh Host whose sessions all negotiate in `codec`: the codec is a
	/// Host property, so every session minted against a shared Host speaks
	/// the same grammar. Pass the Host to
	/// [`RuntimeConfig::adopt_host`](crate::RuntimeConfig::adopt_host),
	/// or, with FFI TCP enabled, to `tcp::listen` through `tcp::ListenOptions`.
	pub fn with_codec(codec: Codec) -> Result<Host> {
		Host::with_options(HostOptions::with_codec(codec))
	}

	/// A fresh Host from [`HostOptions`] (codec + local-turn budget).
	pub fn with_options(options: HostOptions) -> Result<Host> {
		let mut seed = [0u8; 32];
		getrandom::fill(&mut seed).map_err(|error| {
			Error::with_detail(sys::ERR_IO, format!("drawing the Host identity seed failed: {error}"))
		})?;
		Host::from_seed_with_options(seed, options)
	}

	/// A Host whose retained Ed25519 identity is reconstructed from `seed`.
	/// This keeps a keyed-TCP designator stable across a rebind while each
	/// session still receives a fresh signing key (ADR-0028).
	/// Omitted profile options use the generated C ABI defaults.
	pub fn from_seed(seed: [u8; 32]) -> Result<Host> {
		Host::from_seed_with_options(seed, HostOptions::default())
	}

	/// [`Self::from_seed`] with full [`HostOptions`] (codec + local-turn budget).
	pub fn from_seed_with_options(seed: [u8; 32], options: HostOptions) -> Result<Host> {
		Ok(Host {
			shared: HostShared::new(
				seed,
				options.codec,
				options.captp_version,
				options.features,
				options.local_turn_budget,
				None,
			)?,
		})
	}

	/// Apply selective limits to peers minted after this call.
	pub fn set_session_limits(&self, options: SessionLimitOptions) -> Result<()> {
		self.shared.set_session_limits(options)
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

	/// Give back one occurrence, even after its arrival session closes.
	/// A consumed release spends every clone. A refusal leaves the caller
	/// holding the occurrence, including when automatic cleanup is off.
	pub fn release(&self, reference: &Ref) -> Result<()> {
		self.shared.guard_handle()?;
		crate::gc::release_ref(&self.shared, reference)
	}

	/// Choose the default release policy for Session outcomes (ADR-0025).
	/// On by default: the last `Ref` clone's drop releases its occurrence,
	/// with any required `op:gc-exports`. When off, raw received capabilities
	/// need explicit release. The setting applies to outcomes minted after
	/// this call on every session. Explicit ownership operations, including
	/// `Host::spawn`, `Ref::retain_for` and `RemotePromise::with_owned_outcome`,
	/// retain their own final-drop cleanup independently of this default.
	pub fn set_release_on_drop(&self, enabled: bool) -> Result<()> {
		// SAFETY: `self.shared.raw()` is this `HostShared`'s handle from `glowcap_host_new_in`, which the callee
		// refuses as a null host once teardown has cleared it.
		check_host(unsafe { ffi::glowcap_host_set_release_on_drop(self.shared.raw(), u32::from(enabled)) })
	}

	/// Claim every callerless failure retained by this Host's allocation
	/// context. This is the same queue a caller-supplied [`Context`] exposes.
	/// Returned and close-barrier failures are not duplicated here, except that
	/// storage which cannot advance fails its own waiters and is listed too.
	pub fn take_failures(&self) -> Result<Vec<crate::FailureEvent>> {
		let context = self.shared.retained_context();
		let mut failures = Vec::new();
		while let Some(failure) = context.next_failure()? {
			failures.push(failure);
		}
		Ok(failures)
	}

	/// Retain and select this Host's complete acceptable location. Later
	/// sessions advertise it regardless of their transport. Existing sessions
	/// retain the locator their hello signed.
	pub fn set_advertised_locator(&self, locator: &Locator) -> Result<()> {
		self.shared.set_advertised_locator(locator)
	}

	/// Remove this Host's retained locator for `transport`.
	pub fn remove_advertised_locator(&self, transport: &str) -> Result<()> {
		self.shared.remove_advertised_locator(transport)
	}

	/// The canonical key designator (64 lowercase hex digits) for this host's
	/// identity seed: what a keyed-tcp locator names as its designator.
	pub fn designator(&self) -> Result<String> {
		let mut out = [0u8; 64];
		// SAFETY: `self.shared.seed` is the Host's `[u8; 32]` identity seed, live for the call, and the callee reads
		// `seed.len()` bytes from it; `out` is a local `[u8; 64]` the callee writes at most `out.len()` bytes into.
		check_host(unsafe {
			ffi::glowcap_host_designator_from_seed(
				self.shared.seed.as_ptr(),
				self.shared.seed.len(),
				out.as_mut_ptr(),
				out.len(),
			)
		})?;
		Ok(String::from_utf8_lossy(&out).into_owned())
	}

	/// This host's name on a sealed transport (128 lowercase hex digits): what
	/// a `noise-tcp` or `noise-relay` locator names as its designator. Its
	/// first 64 digits are [`Host::designator`]. Each call derives the host's
	/// ML-DSA-87 key again, so keep the result.
	pub fn sealed_designator(&self) -> Result<String> {
		let mut out = [0u8; 128];
		// SAFETY: as `designator` above, for the seed and a local `[u8; 128]`.
		check_host(unsafe {
			ffi::glowcap_host_sealed_designator_from_seed(
				self.shared.seed.as_ptr(),
				self.shared.seed.len(),
				out.as_mut_ptr(),
				out.len(),
			)
		})?;
		Ok(String::from_utf8_lossy(&out).into_owned())
	}

	/// A Host with a fresh durable identity inside a caller-supplied
	/// allocation scope. The Host retains the Context's allocator through
	/// native release. Keep the public Context to drain failures after release.
	pub fn new_in(context: &Context, options: HostOptions) -> Result<Host> {
		let mut seed = [0u8; 32];
		getrandom::fill(&mut seed).map_err(|_| Error::with_detail(sys::ERR_INTERNAL, "no OS entropy".to_string()))?;
		Host::from_seed_with_options_in(seed, options, context)
	}

	/// [`Self::from_seed_with_options`] inside a caller-supplied allocation scope.
	/// See [`Self::new_in`] for the ownership order.
	pub fn from_seed_with_options_in(seed: [u8; 32], options: HostOptions, context: &Context) -> Result<Host> {
		Ok(Host {
			shared: HostShared::new(
				seed,
				options.codec,
				options.captp_version,
				options.features,
				options.local_turn_budget,
				Some(context),
			)?,
		})
	}

	pub(crate) fn from_shared(shared: Rc<HostShared>) -> Host {
		Host { shared }
	}

	pub(crate) fn shared(&self) -> Rc<HostShared> {
		Rc::clone(&self.shared)
	}

	/// Atomically install explicit byte-fed connectors on this Host. The Host
	/// retains one connector per transport symbol so later handoff redeem uses
	/// the same caller-selected channel authority.
	pub fn install_connectors(&self, connectors: &[crate::Connector]) -> Result<()> {
		self.shared.install_connectors(connectors)
	}

	/// Enliven a complete sturdyref without naming a session (ADR-0007): the
	/// Host selects an open session, joins a matching staged dial, or queues a
	/// DIAL action. An unmatched handshake or competing route plan returns
	/// would-block before allocating a vow. [`Session::enliven`] always uses that
	/// session and checks the peer. Each returned occurrence
	/// releases its application retain on final drop.
	pub async fn enliven(&self, sturdyref: &str) -> Result<Ref> {
		self.enliven_inner(sturdyref, None).await
	}

	/// Enliven a sturdyref whose swiss spelling is defined by `captp_version`,
	/// while this Host still owns live-session selection and dialing.
	pub async fn enliven_for_version(&self, sturdyref: &str, captp_version: CaptpVersion) -> Result<Ref> {
		self.enliven_inner(sturdyref, Some(captp_version)).await
	}

	/// Retain the live exporter session of a capability in this Host. Local,
	/// stale and foreign-Host capabilities have no exporter. The returned owned
	/// handle shares the existing session. It does not dial or add authority.
	/// Use [`Session::relinquish`] to relinquish it without closing other owners.
	pub fn reference_session(&self, reference: &Ref) -> Result<Option<Session>> {
		Ok(self.shared.exporter_for(reference)?.map(Session::owning))
	}

	/// Fetch a named publication at a typed locator. This Host's configured
	/// profile owns version, codec, route admission, and physical dial selection.
	/// Each returned occurrence releases its application retain on final drop.
	pub async fn fetch_at(&self, locator: &Locator, name: &str) -> Result<Ref> {
		self.shared.guard_handle()?;
		let owned = OwnedLocator::new(locator)?;
		let mut vow: u64 = 0;
		// SAFETY: `self.shared.raw()` is the `GlowcapHost` handle owned by this Host's `HostShared`, proven non-null by
		// `guard_handle` above; `owned.borrow_view()?` is a view into the `OwnedLocator` local, which is dropped only
		// after the call, and `name` is a `&str` borrowed for the call; the header says the locator and name are
		// borrowed and staged work keeps its own copy. `vow` is a local out-parameter the callee fills.
		check_host(unsafe {
			ffi::glowcap_host_fetch_at(
				self.shared.raw(),
				owned.borrow_view()?,
				name.as_ptr(),
				name.len(),
				&mut vow,
			)
		})?;
		drop(owned);
		self.shared.owned_vow_minted(vow);
		let _release = crate::gc::VowGuard::new(&self.shared, vow);
		match self.shared.observe_vow(vow).await? {
			Argument::Reference(reference) => Ok(reference),
			_ => Err(crate::promise::not_a_capability("fetch")),
		}
	}

	async fn enliven_inner(&self, sturdyref: &str, captp_version: Option<CaptpVersion>) -> Result<Ref> {
		self.shared.guard_handle()?;
		let mut vow: u64 = 0;
		// SAFETY: `self.shared.raw()` is the `GlowcapHost` handle owned by this Host's `HostShared`, proven non-null by
		// `guard_handle` above; `sturdyref` is a `&str` borrowed for the call and `vow` is a local out-parameter the
		// callee fills in either arm.
		check_host(unsafe {
			match captp_version {
				Some(version) => ffi::glowcap_host_enliven_for_version(
					self.shared.raw(),
					version.to_c(),
					sturdyref.as_ptr(),
					sturdyref.len(),
					&mut vow,
				),
				None => ffi::glowcap_host_enliven(self.shared.raw(), sturdyref.as_ptr(), sturdyref.len(), &mut vow),
			}
		})?;
		// The vow may be parked on a dial with no session of its own, which is
		// exactly the `None` session row the vow table already admits.
		// Host-level results own one application occurrence even without an
		// arrival Session. Track it before progress, including cache hits and
		// completed replies whose observer is subsequently cancelled.
		self.shared.owned_vow_minted(vow);
		let _release = crate::gc::VowGuard::new(&self.shared, vow);
		match self.shared.observe_vow(vow).await? {
			Argument::Reference(reference) => Ok(reference),
			_ => Err(crate::promise::not_a_capability("enliven")),
		}
	}
}
