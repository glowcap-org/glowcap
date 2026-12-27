//! Connection establishment: the dial state machine (blocking and
//! start/finish/cancel), the acceptor stash, and the failure-code mapping
//! every establishment path reports through.

mod failure;

use super::*;
use failure::{DialFailure, report_text};
use std::collections::hash_map::Entry;

/// The acceptor side of an endpoint's scale surface: connections the acceptor
/// task has pulled off the wire, waiting for `endpoint_try_accept` to claim
/// them. Built (and the task spawned) by `endpoint_set_nonblocking_accept`.
pub(crate) struct AcceptState {
	pub(crate) queue: Mutex<super::admission::Queue<AcceptedRaw>>,
}

/// One accepted connection the acceptor task produced but the loop has not yet
/// claimed: the QUIC connection and its first bidirectional stream, carried by
/// value (every part is `Send`) so the task never holds a raw handle pointer.
pub(crate) struct AcceptedRaw {
	pub(crate) conn: Connection,
	pub(crate) send: SendStream,
	pub(crate) recv: RecvStream,
}

/// One endpoint's in-flight and completed outbound dials. A request id exists
/// in exactly one state until `finish_connect` consumes it. The endpoint owns a
/// successful raw connection, or the failure that replaced it, until that
/// transfer.
pub(crate) struct DialState {
	table: Mutex<DialTable>,
	readiness: Arc<Readiness>,
}

#[derive(Default)]
struct DialTable {
	entries: HashMap<usize, DialEntry>,
	generation: u64,
}

/// Names one admitted dial for the task that runs it. The caller may reuse a
/// request id once `finish_connect` has consumed its row, while the earlier
/// task is still unwinding from its abort. The id alone would let that task
/// complete the later dial with a connection to the earlier target.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) struct Admission {
	request_id: usize,
	generation: u64,
}

enum DialEntry {
	Pending {
		generation: u64,
		abort: Option<tokio::task::AbortHandle>,
	},
	Terminal(Result<AcceptedRaw, DialFailure>),
}

/// The one place a dial task settles its row, when the task ends. A task that
/// ends without a result panicked inside the dial, and its request still gets
/// its one `EV_CONNECT`. A cancelled task's row is already terminal.
pub(crate) struct DialOutcome {
	dials: Arc<DialState>,
	admission: Admission,
	pub(crate) result: Option<Result<AcceptedRaw, DialFailure>>,
}

impl DialOutcome {
	pub(crate) fn new(dials: Arc<DialState>, admission: Admission) -> Self {
		Self {
			dials,
			admission,
			result: None,
		}
	}
}

impl Drop for DialOutcome {
	fn drop(&mut self) {
		let result = self.result.take().unwrap_or_else(|| Err(DIAL_LOST.into()));
		self.dials.complete(self.admission, result);
	}
}

/// Effects of a cancellation run only after releasing the table lock.
struct Cancelled {
	request_id: usize,
	abort: Option<tokio::task::AbortHandle>,
}

impl DialEntry {
	fn cancel(&mut self, request_id: usize) -> Option<Cancelled> {
		let Self::Pending { abort, .. } = self else { return None };
		let abort = abort.take();
		*self = Self::Terminal(Err(DialFailure::code_only(DIAL_CANCELED)));
		Some(Cancelled { request_id, abort })
	}
}

impl DialTable {
	/// Check capacity and assign the generation in the same critical section.
	fn admit(&mut self, request_id: usize) -> Result<Admission, i32> {
		let full = self.entries.len() >= DIAL_ADMISSION_BOUND;
		let Entry::Vacant(slot) = self.entries.entry(request_id) else {
			return Err(DIAL_INVALID);
		};
		if full {
			return Err(DIAL_BUSY);
		}
		let generation = self.generation.checked_add(1).ok_or(DIAL_LOST)?;
		self.generation = generation;
		slot.insert(DialEntry::Pending {
			generation,
			abort: None,
		});
		Ok(Admission { request_id, generation })
	}

	fn finish(&mut self, request_id: usize) -> Result<AcceptedRaw, DialFailure> {
		let Entry::Occupied(slot) = self.entries.entry(request_id) else {
			return Err(DIAL_INVALID.into());
		};
		if matches!(slot.get(), DialEntry::Pending { .. }) {
			return Err(DIAL_PENDING.into());
		}
		let DialEntry::Terminal(result) = slot.remove() else {
			unreachable!()
		};
		result
	}

	fn pending(&mut self, admission: Admission) -> Option<&mut DialEntry> {
		let entry = self.entries.get_mut(&admission.request_id)?;
		match entry {
			DialEntry::Pending { generation, .. } if *generation == admission.generation => Some(entry),
			_ => None,
		}
	}
}

impl DialState {
	pub(crate) fn admit(&self, request_id: usize) -> Result<Admission, i32> {
		self.table.lock().unwrap().admit(request_id)
	}

	/// A task which lost its admission must never arm a replacement dial.
	fn arm(&self, admission: Admission, task: &tokio::task::JoinHandle<()>) {
		{
			let mut table = self.table.lock().unwrap();
			if let Some(DialEntry::Pending { abort, .. }) = table.pending(admission) {
				*abort = Some(task.abort_handle());
				return;
			}
		}
		task.abort();
	}

	pub(crate) fn complete(&self, admission: Admission, result: Result<AcceptedRaw, DialFailure>) {
		{
			let mut table = self.table.lock().unwrap();
			let Some(entry) = table.pending(admission) else { return };
			*entry = DialEntry::Terminal(result);
		}
		self.readiness.signal(admission.request_id, EV_CONNECT);
	}

	fn publish_cancel(&self, cancelled: Cancelled) {
		if let Some(abort) = cancelled.abort {
			abort.abort();
		}
		self.readiness.signal(cancelled.request_id, EV_CONNECT);
	}

	fn cancel(&self, request_id: usize) -> bool {
		let cancelled = {
			let mut table = self.table.lock().unwrap();
			let Some(entry) = table.entries.get_mut(&request_id) else {
				return false;
			};
			entry.cancel(request_id)
		};
		if let Some(cancelled) = cancelled {
			self.publish_cancel(cancelled);
		}
		true
	}

	pub(crate) fn cancel_all(&self) {
		let cancelled: Vec<_> = self
			.table
			.lock()
			.unwrap()
			.entries
			.iter_mut()
			.filter_map(|(&id, entry)| entry.cancel(id))
			.collect();
		for dial in cancelled {
			self.publish_cancel(dial);
		}
	}
}

/// Parse the borrowed public target representation into an owned iroh address.
///
/// # Safety
/// `node_id` must address `node_id_len` readable bytes. When non-null,
/// `addr_hints` must address `addr_hints_len` readable bytes. Neither is
/// modified during the call.
pub(crate) unsafe fn parse_target(
	node_id: *const u8,
	node_id_len: usize,
	addr_hints: *const u8,
	addr_hints_len: usize,
) -> Result<EndpointAddr, i32> {
	if node_id.is_null() {
		return Err(DIAL_INVALID);
	}
	// SAFETY: this function's `# Safety` contract has the caller keep `node_id_len` readable bytes at `node_id` that
	// nothing modifies during the call; the slice is borrowed only while `from_utf8` validates it, and
	// `EndpointId::from_str` copies it into an owned id.
	let Some(id_bytes) = (unsafe { caller_slice(node_id, node_id_len) }) else {
		return Err(DIAL_INVALID);
	};
	// SAFETY: the same contract has the caller keep `addr_hints_len` readable bytes at `addr_hints` that nothing
	// modifies during the call; the loop below parses owned `SocketAddr` values from the slice and keeps none of it.
	let Some(hint_bytes) = (unsafe { caller_slice(addr_hints, addr_hints_len) }) else {
		return Err(DIAL_INVALID);
	};
	let id_str = std::str::from_utf8(id_bytes).map_err(|_| DIAL_INVALID)?;
	let id = EndpointId::from_str(id_str).map_err(|_| DIAL_INVALID)?;
	let mut addr = EndpointAddr::new(id);
	if !hint_bytes.is_empty() {
		let hints = std::str::from_utf8(hint_bytes).map_err(|_| DIAL_INVALID)?;
		for hint in hints.split(',') {
			let hint = hint.trim();
			if hint.is_empty() {
				continue;
			}
			let sock = SocketAddr::from_str(hint).map_err(|_| DIAL_INVALID)?;
			addr = addr.with_ip_addr(sock);
		}
	}
	Ok(addr)
}

pub(crate) fn connection_failure_code(error: &ConnectionError) -> i32 {
	match error {
		ConnectionError::TimedOut => DIAL_TIMEOUT,
		ConnectionError::ConnectionClosed(_) | ConnectionError::ApplicationClosed(_) => DIAL_REFUSED,
		_ => DIAL_UNREACHABLE,
	}
}

/// Every iroh connect error maps onto one dial code by what an embedder may do
/// about it: retry a path fault, refuse to retry a closed endpoint or a
/// rejected handshake, reject an invalid target. Folding all of them into
/// "unreachable" once made a closed endpoint look like a transient network
/// fault, and the driver retried a dial that could never succeed.
pub(crate) fn connect_failure_code(error: &ConnectError) -> i32 {
	use iroh::endpoint::{ConnectWithOptsError, ConnectingError};
	match error {
		ConnectError::Connect { source, .. } => match source {
			ConnectWithOptsError::EndpointClosed { .. } => DIAL_CLOSED,
			ConnectWithOptsError::SelfConnect { .. } | ConnectWithOptsError::InvalidAlpn { .. } => DIAL_INVALID,
			ConnectWithOptsError::LocallyRejected { .. } => DIAL_REFUSED,
			_ => DIAL_UNREACHABLE,
		},
		ConnectError::Connecting { source, .. } => match source {
			ConnectingError::ConnectionError { source, .. } => connection_failure_code(source),
			ConnectingError::HandshakeFailure { .. } | ConnectingError::LocallyRejected { .. } => DIAL_REFUSED,
			_ => DIAL_UNREACHABLE,
		},
		ConnectError::Connection { source, .. } => connection_failure_code(source),
		_ => DIAL_UNREACHABLE,
	}
}

/// Establish the QUIC connection and its one bidirectional stream, or say
/// exactly why not. The code classifies. The text is iroh's own account, or
/// for a local deadline the deadline itself.
async fn dial_raw(
	ep: Endpoint,
	addr: EndpointAddr,
	connect_timeout: std::time::Duration,
) -> Result<AcceptedRaw, DialFailure> {
	let ms = connect_timeout.as_millis();
	// One deadline covers the connection and its stream, as an accepted
	// connection's does.
	let deadline = tokio::time::Instant::now() + connect_timeout;
	let conn = match tokio::time::timeout_at(deadline, ep.connect(addr, ALPN)).await {
		Ok(Ok(conn)) => conn,
		// `{:#}` is iroh's one-line report: the error and its source chain
		// joined by ": ", which is where the relay, the address, or the QUIC
		// close reason lives.
		Ok(Err(error)) => {
			return Err(DialFailure::described(
				connect_failure_code(&error),
				format_args!("{error:#}"),
			));
		}
		Err(_) => {
			return Err(DialFailure::described(
				DIAL_TIMEOUT,
				format_args!("no QUIC connection within {ms} ms"),
			));
		}
	};
	let (send, recv) = match tokio::time::timeout_at(deadline, conn.open_bi()).await {
		Ok(Ok(streams)) => streams,
		Ok(Err(error)) => {
			return Err(DialFailure::described(
				DIAL_LOST,
				format_args!("connected, then the stream open failed: {error}"),
			));
		}
		Err(_) => {
			return Err(DialFailure::described(
				DIAL_TIMEOUT,
				format_args!("connected, but no bidirectional stream within {ms} ms"),
			));
		}
	};
	Ok(AcceptedRaw { conn, send, recv })
}

pub(crate) fn make_conn(ep: &GlowcapIrohEndpoint, raw: AcceptedRaw) -> Option<*mut GlowcapIrohConn> {
	let id = ep
		.next_conn_id
		.try_update(Ordering::Relaxed, Ordering::Relaxed, |next| next.checked_add(1))
		.ok()?;
	Some(Box::into_raw(Box::new(GlowcapIrohConn {
		id,
		rt: ep.rt.handle().clone(),
		conn: raw.conn,
		send: Mutex::new(Some(raw.send)),
		written: AtomicBool::new(false),
		recv: Mutex::new(Some(raw.recv)),
		nonblocking_transition: Mutex::new(()),
		nb: OnceLock::new(),
		nb_tasks: OnceLock::new(),
		writers: ep.writers.clone(),
	})))
}

pub(crate) fn endpoint_dials(ep: &GlowcapIrohEndpoint) -> Option<&Arc<DialState>> {
	if ep.dials.get().is_none() {
		let readiness = endpoint_readiness(ep)?.clone();
		let _ = ep.dials.set(Arc::new(DialState {
			table: Mutex::default(),
			readiness,
		}));
	}
	ep.dials.get()
}

/// Deliberately blocking convenience for the explicit blocking resident. The
/// evented backend and public ABI use start/finish/cancel below. The failure
/// text is handed to the caller's buffer directly. Nothing is retained.
///
/// # Safety
/// `ep` must be null or a live endpoint handle. Target pointers must address
/// their declared readable lengths and nothing modifies those bytes during the
/// call, and non-null output pointers must be writable. A null `ep` is refused
/// as invalid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn glowcap_iroh_sidecar_connect_blocking(
	ep: *mut GlowcapIrohEndpoint,
	node_id: *const u8,
	node_id_len: usize,
	addr_hints: *const u8,
	addr_hints_len: usize,
	out_code: *mut i32,
	out_text: *mut u8,
	out_text_cap: usize,
	out_text_len: *mut usize,
) -> *mut GlowcapIrohConn {
	let result = catch_unwind(AssertUnwindSafe(|| -> Result<*mut GlowcapIrohConn, DialFailure> {
		// SAFETY: this function's `# Safety` contract makes `ep` null or a live endpoint handle the caller does not free
		// during the call. `as_ref` maps null to `None`, and the borrow ends with this closure.
		let ep = unsafe { ep.as_ref() }.ok_or(DIAL_INVALID)?;
		// SAFETY: the `# Safety` contract has the caller keep `node_id` and `addr_hints` readable and unmodified for their
		// declared lengths through the call, which is what `parse_target` requires; it returns an owned `EndpointAddr`, so
		// nothing borrows those bytes afterward.
		let addr = unsafe { parse_target(node_id, node_id_len, addr_hints, addr_hints_len) }?;
		let raw = ep.rt.block_on(dial_raw(ep.ep.clone(), addr, ep.connect_timeout))?;
		make_conn(ep, raw).ok_or(DialFailure::code_only(DIAL_LOST))
	}));
	let (handle, failure) = match result {
		Ok(Ok(handle)) => (handle, None),
		Ok(Err(failure)) => (std::ptr::null_mut(), Some(failure)),
		Err(_) => (std::ptr::null_mut(), Some(DialFailure::code_only(DIAL_LOST))),
	};
	// SAFETY: the `# Safety` contract requires every non-null output pointer to be writable, and `as_mut` maps null to
	// `None`.
	if let Some(slot) = unsafe { out_code.as_mut() } {
		*slot = failure.as_ref().map_or(DIAL_OK, |failure| failure.code);
	}
	// SAFETY: the caller provides the optional writable text and length outputs for this call.
	unsafe { report_text(failure.as_ref(), out_text, out_text_cap, out_text_len) };
	handle
}

/// Admit one outbound dial without blocking. Borrowed target bytes are parsed
/// before return. The endpoint owns the Tokio task and terminal result. The
/// bounded request table returns `DIAL_BUSY` without minting an event when full.
///
/// # Safety
/// `ep` must be null or a live endpoint handle. Target pointers must address
/// their declared readable lengths and nothing modifies those bytes during the
/// call. A null `ep` is refused as invalid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn glowcap_iroh_sidecar_endpoint_start_connect(
	ep: *mut GlowcapIrohEndpoint,
	request_id: usize,
	node_id: *const u8,
	node_id_len: usize,
	addr_hints: *const u8,
	addr_hints_len: usize,
) -> i32 {
	let result = catch_unwind(AssertUnwindSafe(|| -> Result<(), i32> {
		// SAFETY: this function's `# Safety` contract makes `ep` null or a live endpoint handle the caller does not free
		// during the call. `as_ref` maps null to `None`, the borrow ends with this closure, and the spawned task clones
		// `ep.ep` rather than keeping the reference.
		let ep = unsafe { ep.as_ref() }.ok_or(DIAL_INVALID)?;
		if request_id == 0 {
			return Err(DIAL_INVALID);
		}
		// SAFETY: as `glowcap_iroh_sidecar_connect_blocking` above, for `node_id` and `addr_hints`; the parsed
		// `EndpointAddr` is owned, so the spawned dial task holds none of the caller's bytes.
		let addr = unsafe { parse_target(node_id, node_id_len, addr_hints, addr_hints_len) }?;
		let dials = endpoint_dials(ep).ok_or(DIAL_LOST)?.clone();
		let admission = dials.admit(request_id)?;
		let task_dials = dials.clone();
		let endpoint = ep.ep.clone();
		let timeout = ep.connect_timeout;
		let task = ep.rt.spawn(async move {
			let mut outcome = DialOutcome::new(task_dials, admission);
			outcome.result = Some(dial_raw(endpoint, addr, timeout).await);
		});
		dials.arm(admission, &task);
		Ok(())
	}));
	match result {
		Ok(Ok(())) => DIAL_OK,
		Ok(Err(code)) => code,
		Err(_) => DIAL_LOST,
	}
}

/// Consume one terminal dial result. Returns the dial classification and writes
/// the owned connection on success, or the retained failure text into the
/// caller's buffer. A pending request returns DIAL_PENDING and leaves its row.
///
/// # Safety
/// `ep` must be null or a live endpoint handle, `out_conn` must be null or
/// writable, and non-null text outputs must address their declared capacities.
/// A null `ep` or `out_conn` is refused as invalid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn glowcap_iroh_sidecar_endpoint_finish_connect(
	ep: *mut GlowcapIrohEndpoint,
	request_id: usize,
	out_conn: *mut *mut GlowcapIrohConn,
	out_text: *mut u8,
	out_text_cap: usize,
	out_text_len: *mut usize,
) -> i32 {
	let result = catch_unwind(AssertUnwindSafe(|| -> Result<(), DialFailure> {
		// SAFETY: this function's `# Safety` contract makes `ep` null or a live endpoint handle the caller does not free
		// during the call. `as_ref` maps null to `None`, and the borrow ends with this closure.
		let ep = unsafe { ep.as_ref() }.ok_or(DIAL_INVALID)?;
		// SAFETY: the `# Safety` contract makes `out_conn` null or writable for one `*mut GlowcapIrohConn`, and `as_mut`
		// maps null to `None`. Clearing it first leaves null behind a failed call.
		let out_conn = unsafe { out_conn.as_mut() }.ok_or(DIAL_INVALID)?;
		*out_conn = std::ptr::null_mut();
		let Some(dials) = ep.dials.get() else {
			return Err(DIAL_INVALID.into());
		};
		let terminal = dials.table.lock().unwrap().finish(request_id)?;
		// The owned handle `make_conn` just boxed passes to the caller here.
		*out_conn = make_conn(ep, terminal).ok_or(DialFailure::code_only(DIAL_LOST))?;
		Ok(())
	}));
	let failure = match result {
		Ok(Ok(())) => None,
		Ok(Err(failure)) => Some(failure),
		Err(_) => Some(DialFailure::code_only(DIAL_LOST)),
	};
	// SAFETY: the caller provides the optional writable text and length outputs for this call.
	unsafe { report_text(failure.as_ref(), out_text, out_text_cap, out_text_len) };
	failure.map_or(DIAL_OK, |failure| failure.code)
}

/// Cancel one admitted dial. The pending-to-canceled winner emits the request's
/// sole terminal event. Canceling an already-terminal request is idempotent.
///
/// # Safety
/// `ep` must be null or a live endpoint handle. Null is refused.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn glowcap_iroh_sidecar_endpoint_cancel_connect(
	ep: *mut GlowcapIrohEndpoint,
	request_id: usize,
) -> i32 {
	let result = catch_unwind(AssertUnwindSafe(|| {
		// SAFETY: this function's `# Safety` contract makes `ep` null or a live endpoint handle the caller does not free
		// during the call. `as_ref` maps null to `None`, and the borrow ends with this closure.
		let Some(ep) = (unsafe { ep.as_ref() }) else {
			return DIAL_INVALID;
		};
		match ep.dials.get() {
			Some(dials) if request_id != 0 && dials.cancel(request_id) => DIAL_OK,
			_ => DIAL_INVALID,
		}
	}));
	result.unwrap_or(DIAL_LOST)
}

/// The blocking accept's next connection. A caller that stops waiting leaves
/// its establishments in flight on the endpoint, where the next call finds
/// them.
async fn accept_one(ep: &GlowcapIrohEndpoint) -> Option<AcceptedRaw> {
	let mut establishing = ep.blocking_accepts.lock().await;
	let ((), raw) = establishing
		.next(&ep.ep, ep.connect_timeout, |establishing| {
			(establishing < ACCEPT_QUEUE_BOUND).then_some(())
		})
		.await?;
	Some(raw)
}

/// Wait at most `timeout_ms` for a partner connection and first bidirectional
/// stream, returning an owned connection handle or null with an exact dial code.
/// Timeout is distinct from endpoint close so the resident can retry only the
/// former. A negative timeout is invalid. This is the resident listener's
/// private bounded primitive. It never arms or drains the endpoint readiness
/// queue.
///
/// # Safety
/// `ep` must be null or a live endpoint handle, and `out_code` must be null or
/// writable. Null pointers are refused.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn glowcap_iroh_sidecar_accept_timeout(
	ep: *mut GlowcapIrohEndpoint,
	timeout_ms: i32,
	out_code: *mut i32,
) -> *mut GlowcapIrohConn {
	// SAFETY: this function's `# Safety` contract makes `out_code` null or writable for one `i32`, and `as_mut` maps
	// null to `None`.
	let Some(out_code) = (unsafe { out_code.as_mut() }) else {
		return std::ptr::null_mut();
	};
	let result = catch_unwind(AssertUnwindSafe(|| -> Result<usize, i32> {
		// SAFETY: this function's `# Safety` contract makes `ep` null or a live endpoint handle the caller does not free
		// during the call. `as_ref` maps null to `None`, and the borrow ends with this closure, after its `block_on`.
		let ep = unsafe { ep.as_ref() }.ok_or(DIAL_INVALID)?;
		if timeout_ms < 0 {
			return Err(DIAL_INVALID);
		}
		ep.rt.block_on(async {
			match tokio::time::timeout(
				std::time::Duration::from_millis(u64::try_from(timeout_ms).map_err(|_| DIAL_INVALID)?),
				accept_one(ep),
			)
			.await
			{
				Err(_) => Err(DIAL_TIMEOUT),
				Ok(None) => Err(DIAL_LOST),
				Ok(Some(raw)) => make_conn(ep, raw).map(|handle| handle as usize).ok_or(DIAL_LOST),
			}
		})
	}));
	let (handle, code) = match result {
		Ok(Ok(handle)) => (handle as *mut GlowcapIrohConn, DIAL_OK),
		Ok(Err(code)) => (std::ptr::null_mut(), code),
		Err(_) => (std::ptr::null_mut(), DIAL_LOST),
	};
	*out_code = code;
	handle
}

#[test]
fn exhausted_admissions_never_alias_an_earlier_task() {
	let mut table = DialTable {
		generation: u64::MAX,
		..Default::default()
	};
	assert!(matches!(table.admit(1), Err(DIAL_LOST)));
	assert!(table.entries.is_empty());
}
