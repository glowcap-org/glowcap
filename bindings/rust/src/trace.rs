//! The live timeline producer: a veneer over the FFI tap. The core is the
//! one owner of the facts: `glowcap_host_set_trace` reports every session's
//! open (with the partner's designator, whether a durable identity verified
//! the name, and the codec the handshake negotiated), every
//! message's verb in both directions, and every close. This veneer only
//! stamps time and forwards one flat record per fact in the versioned
//! timeline schema. Even endpoint labeling belongs to the consumer (ocapnviz
//! resolves src/dst from the session-opened it already saw), so nothing here
//! keeps per-session state.
//!
//! Off by default and zero-cost when off: with no sink installed nothing is
//! registered with the core, so its emit sites are one null check.
//!
//! One thread drives one Host in this binding, and the sink registry follows:
//! everything here is thread-local, like the Hosts themselves.

use crate::execution::Instant;
use std::cell::RefCell;
use std::ffi::c_void;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::rc::Rc;

use crate::abi_constants_gen::{
	BINDING_TRACE_PAYLOAD_CAP_BYTES, TRACE_MESSAGE, TRACE_SESSION_CLOSE, TRACE_SESSION_OPEN,
};
use crate::session::DurableProvenance;
use crate::sys::host as ffi;

mod labels;
mod projection;
pub use labels::set_trace_label;
pub use projection::designator_key;
use projection::{base64, captp_version, codec, hex, view};

/// One wire event in the versioned timeline schema (`{v:1, sim_t_ns, kind, …}`).
#[derive(Debug, Clone)]
pub struct TraceEvent {
	pub sim_t_ns: u64,
	pub kind: TraceKind,
	/// This producer's own handle for the session, host-qualified because a
	/// core session id is host-scoped. Not the OCapN Session ID: that is
	/// `session_id` below, which both ends of one session derive alike and
	/// which is therefore the only one that can merge two producers' views.
	pub session: String,
	/// `SessionOpened`: the two ends and the negotiated codec. `a` is this
	/// host's own OCapN Designator, the name a partner knows it by, so
	/// one peer stays one node in a feed several producers share. `b` the
	/// partner's Designator.
	pub a: Option<String>,
	pub b: Option<String>,
	/// `SessionOpened`: the OCapN Transport of `b`'s locator. A designator
	/// does not name a location on its own: the spec requires designator and
	/// transport together to tell two locations apart.
	pub transport: Option<String>,
	/// `SessionOpened`: what the reporting host would like itself called on
	/// screen. Display only: `a` stays the identity a consumer merges on,
	/// and this text does not reach that decision.
	pub a_label: Option<String>,
	/// `SessionOpened`: the implementation this producer runs, always
	/// `"glowcap"` here. A statement about the producer, beside the designator
	/// it calls itself by and the label it would like to be shown under, and on
	/// the same footing as the `provenance` verdict below: a conclusion the
	/// producer states rather than a raw wire fact.
	///
	/// It is stated because this schema is not glowcap's alone, the Goblins
	/// conformance peer publishes the same records, so a consumer cannot read
	/// an implementation off the fact that a record arrived, and a host that
	/// says nothing is unknown to it.
	pub a_profile: Option<&'static str>,
	/// `SessionOpened`: the OCapN Session ID, 64 lowercase hex digits. Both
	/// peers of one session derive the same value, so a consumer merging feeds
	/// can tell that two producers are watching one session rather than two
	/// unrelated ones. None when the partner sent no session key.
	pub session_id: Option<String>,
	pub codec: Option<&'static str>,
	/// `SessionOpened`: the negotiated CapTP profile by its wire spelling
	/// (`"1.0"` / `"glowcap-next"`). Reported beside the codec because the
	/// two are one decision (ADR-0001).
	pub captp_version: Option<&'static str>,
	/// `SessionOpened`: what proved the partner's durable name. Three answers
	/// rather than a yes/no: a partner that claimed no durable name and one
	/// whose claim nothing on its path could prove are different facts.
	pub provenance: DurableProvenance,
	/// `MessageDecoded`: direction and verb. Endpoint labels resolve at the
	/// consumer from the session's open.
	pub outbound: bool,
	pub op: Option<String>,
	/// `MessageDecoded`: the wire frame's true byte length.
	pub len: Option<usize>,
	/// The whole frame, base64, when it fits `PAYLOAD_CAP`.
	pub bytes_b64: Option<String>,
	/// The frame's head when it outgrew the cap: `len` is the true length,
	/// `head_b64` the first cap bytes.
	pub summary: Option<PayloadSummary>,
	/// `MessageDecoded`: a tag over the frame's bytes, lowercase hex, naming
	/// this one message across the two peers that carried it. One frame
	/// crosses one wire, so both ends derive the same tag from the bytes they
	/// hold, with no coordination. A consumer watching a session from both
	/// ends folds their two sightings into one message on this.
	pub digest: Option<String>,
	/// `SessionMeta`: the application's annotation.
	pub meta: Option<SessionMeta>,
}

/// A capped payload: the frame's true length plus its base64 head.
#[derive(Debug, Clone)]
pub struct PayloadSummary {
	pub len: usize,
	pub head_b64: String,
}

/// Payload bytes forwarded per message (whole frame under the cap, head +
/// true length above it).
const PAYLOAD_CAP: usize = BINDING_TRACE_PAYLOAD_CAP_BYTES;

/// What this producer answers when a record asks what it runs. A constant and
/// not an option: the host behind this binding is a glowcap host, and letting
/// an application name itself something else would put a claim on the wire
/// that nothing here could stand behind.
///
/// Each of the four bindings states this word itself, because it is a claim
/// about the binding tier rather than a fact the core or the C ABI carries, so
/// there is no declaration to generate it from. `zig build source-check`
/// (`checkTraceViewerVocabulary`) holds all four against each other, against
/// the viewer that reads them, and against the Goblins conformance publisher,
/// which states a different word and must keep stating it.
const SELF_PROFILE: &str = "glowcap";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TraceKind {
	SessionOpened,
	MessageDecoded,
	SessionClosed,
	/// An application annotation about the session (`annotate_session`).
	SessionMeta,
}

/// An application's claim about a session: see `annotate_session`. A
/// `None` label withdraws the claim a viewer was showing.
#[derive(Debug, Clone)]
pub struct SessionMeta {
	pub label: Option<String>,
}

pub type TraceSink = Box<dyn Fn(&TraceEvent)>;

type TraceCallback = Rc<dyn Fn(&TraceEvent)>;

fn emit_record(context: &crate::ContextInner, diagnostic_id: u64, sink: TraceCallback, record: TraceEvent) {
	// Trace observation must not become protocol control flow. In particular,
	// Host-driving re-entry is refused by the C ABI, and a panic must never
	// cross the C callback.
	if let Err(payload) = catch_unwind(AssertUnwindSafe(|| sink(&record))) {
		context.report_failure(
			crate::FailureLayer::ApplicationObserver,
			crate::FailureScope::Host,
			diagnostic_id,
			0,
			"trace.sink",
			&crate::Error::with_detail(crate::sys::ERR_INTERNAL, crate::panic_message(payload.as_ref())),
		);
	}
}

/// Annotate a session with application metadata: the SET half of the
/// three-layer annotation channel (set where meaning lives, pass through
/// dumb, use at the edge): the application that knows what a session MEANS
/// (a chat server that knows which member it carries) states it here, and
/// the record rides the same stream as the protocol facts, named for the
/// same session row the tap names. An annotation is a claim, never
/// identity, and `None` withdraws it: a member leaving the room the label
/// named them in is one visible change in the picture rather than a name
/// frozen at whatever was said first. No sink installed, or a host the
/// trace never attached: silently nothing, like every other trace emit.
pub fn annotate_session(session: &crate::Session, label: Option<&str>) {
	let (host_raw, session_raw) = session.trace_handles();
	if session_raw.is_null() {
		return;
	}
	let Some((context, diagnostic_id, sink, cookie, sim_t_ns)) = STATE.with(|state| {
		let state = state.borrow();
		let sink = state.sink.clone()?;
		let host = state.hosts.iter().find(|h| h.raw == host_raw)?;
		Some((
			Rc::clone(&host.context),
			host.diagnostic_id,
			sink,
			host.cookie,
			state.t0.elapsed().as_nanos() as u64,
		))
	}) else {
		return;
	};
	let mut id: u64 = 0;
	// SAFETY: `session_raw` is non-null (checked above), the live `Session`'s handle from `trace_handles`; `id` is a
	// local out-parameter the callee writes.
	let code = unsafe { ffi::glowcap_host_session_trace_id(session_raw, &mut id) };
	if code != 0 {
		return;
	}
	emit_record(
		&context,
		diagnostic_id,
		sink,
		TraceEvent {
			sim_t_ns,
			kind: TraceKind::SessionMeta,
			session: format!("live-h{cookie}-s{id}"),
			a: None,
			b: None,
			a_label: None,
			a_profile: None,
			transport: None,
			session_id: None,
			codec: None,
			captp_version: None,
			provenance: DurableProvenance::Unauthenticated,
			outbound: false,
			op: None,
			len: None,
			bytes_b64: None,
			summary: None,
			digest: None,
			meta: Some(SessionMeta {
				label: label.map(str::to_owned),
			}),
		},
	);
}

struct TracedHost {
	raw: *mut ffi::GlowcapHost,
	/// The small integer passed as the callback ctx so a record can carry
	/// which host it came from (the Names rule: a bare host-scoped id needs
	/// its namespace named, or two hosts in one process collide).
	cookie: usize,
	/// The host's own key designator, the name a partner knows it by.
	designator: String,
	context: Rc<crate::ContextInner>,
	diagnostic_id: u64,
}

struct TraceState {
	sink: Option<TraceCallback>,
	/// Identity of the current installation. Pointer identity lets an older
	/// uninstall closure recognize a replacement without an exhaustible counter.
	installation: Option<Rc<()>>,
	/// The display label the application chose for its own endpoint, or None.
	self_label: Option<String>,
	t0: Instant,
	/// Sorted by cookie so a replay can recheck each Host after callbacks.
	hosts: Vec<TracedHost>,
	next_cookie: usize,
}

impl TraceState {
	fn host(&self, cookie: usize) -> Option<&TracedHost> {
		let index = self.hosts.binary_search_by_key(&cookie, |host| host.cookie).ok()?;
		Some(&self.hosts[index])
	}

	fn register(
		&mut self,
		raw: *mut ffi::GlowcapHost,
		designator: String,
		context: Rc<crate::ContextInner>,
		diagnostic_id: u64,
	) -> usize {
		// Issued cookies increase until wrap. Only then can a live Host
		// occupy the next cookie or follow it in the sorted registry.
		let (cookie, index) = loop {
			let cookie = self.next_cookie;
			self.next_cookie = cookie.wrapping_add(1).max(1);
			if self.hosts.last().is_none_or(|host| host.cookie < cookie) {
				break (cookie, self.hosts.len());
			}
			if let Err(index) = self.hosts.binary_search_by_key(&cookie, |host| host.cookie) {
				break (cookie, index);
			}
		};
		self.hosts.insert(
			index,
			TracedHost {
				raw,
				cookie,
				designator,
				context,
				diagnostic_id,
			},
		);
		cookie
	}
}

impl Drop for TraceState {
	fn drop(&mut self) {
		// Hosts held by another TLS owner may outlive this registry. Disarm
		// their FFI callbacks before the sink and registry context retire.
		for host in &self.hosts {
			// SAFETY: `host.raw` is a handle `attach_host` registered and `detach_host` removes on release, so it is
			// live; a null callback clears the tap, and the null ctx is never read.
			unsafe { ffi::glowcap_host_set_trace(host.raw, None, std::ptr::null_mut()) };
		}
	}
}

thread_local! {
	static STATE: RefCell<TraceState> = RefCell::new(TraceState {
		sink: None,
		installation: None,
		self_label: None,
		t0: Instant::now(),
		hosts: Vec::new(),
		next_cookie: 1,
	});
}

type ProjectedTrace = (Rc<crate::ContextInner>, u64, TraceCallback, TraceEvent);

fn project_ffi_event(cookie: usize, ev: &ffi::GlowcapTraceEvent) -> crate::Result<Option<ProjectedTrace>> {
	STATE.with(|state| {
		let state = state.try_borrow().map_err(|_| {
			crate::Error::with_detail(
				crate::sys::ERR_INTERNAL,
				"trace callback re-entered its binding state".into(),
			)
		})?;
		let Some(sink) = state.sink.clone() else {
			return Ok(None);
		};
		let host = state.host(cookie).ok_or_else(|| {
			crate::Error::with_detail(
				crate::sys::ERR_INTERNAL,
				format!("glowcap ABI invoked trace callback for unknown host cookie {cookie}"),
			)
		})?;
		let sim_t_ns = state.t0.elapsed().as_nanos() as u64;
		let session = format!("live-h{}-s{}", cookie, ev.session);
		let record = match ev.kind {
			k if k == TRACE_SESSION_OPEN => TraceEvent {
				sim_t_ns,
				kind: TraceKind::SessionOpened,
				session,
				a: Some(host.designator.clone()),
				a_label: state.self_label.clone(),
				a_profile: Some(SELF_PROFILE),
				// SAFETY: `ev` is the `GlowcapTraceEvent` the core handed this trace callback, borrowed until it returns.
				b: Some(
					unsafe { view(ev.designator, ev.designator_len, "designator") }?
						.unwrap_or_else(|| String::from("peer")),
				),
				// SAFETY: as `b` above.
				transport: unsafe { view(ev.transport, ev.transport_len, "transport") }?,
				// SAFETY: as `b` above.
				session_id: unsafe { view(ev.session_id, ev.session_id_len, "session id") }?,
				codec: Some(codec(ev.codec)?),
				captp_version: Some(captp_version(ev.captp_version)?),
				provenance: DurableProvenance::from_abi(ev.provenance)?,
				outbound: false,
				op: None,
				len: None,
				bytes_b64: None,
				summary: None,
				digest: None,
				meta: None,
			},
			k if k == TRACE_MESSAGE => {
				// The frame is borrowed for this call, so the payload copy
				// happens here or never: whole frame under the cap, head +
				// true length above it.
				let total_len = if ev.frame_total_len == 0 {
					ev.frame_len
				} else {
					ev.frame_total_len
				};
				let (len, bytes_b64, summary) = if total_len == 0 {
					(None, None, None)
				} else if ev.frame_len > total_len {
					return Err(crate::Error::with_detail(
						crate::sys::ERR_INTERNAL,
						"glowcap ABI returned a trace frame prefix longer than its total length".into(),
					));
				} else if ev.frame_len > 0 {
					if ev.frame.is_null() {
						return Err(crate::Error::with_detail(
							crate::sys::ERR_INTERNAL,
							"glowcap ABI returned a null trace frame with nonzero length".into(),
						));
					}
					// SAFETY: `ev.frame` is non-null (checked above) and the core wrote `ev.frame_len` bytes there,
					// borrowed for this callback; `base64` copies them before it returns.
					let frame = unsafe { std::slice::from_raw_parts(ev.frame, ev.frame_len) };
					if total_len <= PAYLOAD_CAP && frame.len() >= total_len {
						(Some(total_len), Some(base64(&frame[..total_len])), None)
					} else {
						(
							Some(total_len),
							None,
							Some(PayloadSummary {
								len: total_len,
								head_b64: base64(&frame[..frame.len().min(PAYLOAD_CAP)]),
							}),
						)
					}
				} else {
					(Some(total_len), None, None)
				};
				TraceEvent {
					sim_t_ns,
					kind: TraceKind::MessageDecoded,
					session,
					a: None,
					b: None,
					a_label: None,
					a_profile: None,
					transport: None,
					session_id: None,
					codec: None,
					captp_version: None,
					provenance: DurableProvenance::Unauthenticated,
					outbound: match ev.outbound {
						0 => false,
						1 => true,
						other => {
							return Err(crate::Error::with_detail(
								crate::sys::ERR_INTERNAL,
								format!("glowcap ABI returned unknown trace direction {other}"),
							));
						}
					},
					// SAFETY: `ev` is the `GlowcapTraceEvent` the core handed this trace callback, borrowed until it returns.
					op: unsafe { view(ev.verb, ev.verb_len, "verb") }?,
					len,
					bytes_b64,
					summary,
					digest: Some(hex(&ev.digest)),
					meta: None,
				}
			}
			k if k == TRACE_SESSION_CLOSE => TraceEvent {
				sim_t_ns,
				kind: TraceKind::SessionClosed,
				session,
				a: None,
				b: None,
				a_label: None,
				a_profile: None,
				transport: None,
				session_id: None,
				codec: None,
				captp_version: None,
				provenance: DurableProvenance::Unauthenticated,
				outbound: false,
				op: None,
				len: None,
				bytes_b64: None,
				summary: None,
				digest: None,
				meta: None,
			},
			other => {
				return Err(crate::Error::with_detail(
					crate::sys::ERR_INTERNAL,
					format!("glowcap ABI returned unknown trace event kind {other}"),
				));
			}
		};
		Ok(Some((Rc::clone(&host.context), host.diagnostic_id, sink, record)))
	})
}

fn report_callback_failure(cookie: usize, operation: &str, error: crate::Error) {
	let owner = STATE.with(|state| {
		let state = state.try_borrow().ok()?;
		let host = state.host(cookie)?;
		Some((Rc::clone(&host.context), host.diagnostic_id))
	});
	if let Some((context, diagnostic_id)) = owner {
		context.report_failure(
			crate::FailureLayer::Binding,
			crate::FailureScope::Host,
			diagnostic_id,
			0,
			operation,
			&error,
		);
	} else {
		crate::record_runtime_failure(crate::FailureLayer::Binding, operation, error);
	}
}

unsafe extern "C" fn on_ffi_event(ctx: *mut c_void, event: *const ffi::GlowcapTraceEvent) {
	let cookie = ctx as usize;
	let _callback = crate::trampoline::CallbackGuard::enter();
	let projected = catch_unwind(AssertUnwindSafe(|| {
		if event.is_null() {
			return Err(crate::Error::with_detail(
				crate::sys::ERR_INTERNAL,
				"glowcap ABI invoked trace callback with a null event".into(),
			));
		}
		// SAFETY: `event` is non-null (checked above): the `GlowcapTraceEvent` the core passes to this callback,
		// borrowed for the callback and not retained past it.
		project_ffi_event(cookie, unsafe { &*event })
	}));
	match projected {
		Ok(Ok(Some((context, diagnostic_id, sink, record)))) => emit_record(&context, diagnostic_id, sink, record),
		Ok(Ok(None)) => {}
		Ok(Err(error)) => report_callback_failure(cookie, "trace.decode", error),
		Err(payload) => report_callback_failure(
			cookie,
			"trace.callback",
			crate::Error::with_detail(crate::sys::ERR_INTERNAL, crate::panic_message(payload.as_ref())),
		),
	}
}

/// Install the sink (replacing any prior one), start the clock, and register
/// the FFI tap on every live Host on this thread (a Host minted later
/// registers itself). Returns an uninstall that also clears the FFI tap.
/// `self_label`, when given, is what the producing application would like its
/// own endpoint CALLED: a display name beside the identity, never instead of
/// it: the `a` endpoint stays the host's own key designator, the name a
/// partner knows it by and the only one two producers can agree on.
pub fn enable_trace(sink: TraceSink, self_label: Option<&str>) -> impl FnOnce() + use<> {
	let installation = Rc::new(());
	// A replaced sink leaves the registry before it drops: what it captured may release a Host, which borrows
	// the registry again.
	let (replaced, cookies) = STATE.with(|state| {
		let mut state = state.borrow_mut();
		state.installation = Some(Rc::clone(&installation));
		let replaced = state.sink.replace(Rc::from(sink));
		state.self_label = self_label.map(str::to_string);
		state.t0 = Instant::now();
		(replaced, state.hosts.iter().map(|h| h.cookie).collect::<Vec<_>>())
	});
	drop(replaced);
	install_tap(cookies);
	move || {
		let retired = STATE.with(|state| {
			let mut state = state.borrow_mut();
			if !state
				.installation
				.as_ref()
				.is_some_and(|current| Rc::ptr_eq(current, &installation))
			{
				return None;
			}
			state.installation = None;
			Some((
				state.sink.take(),
				state.hosts.iter().map(|h| (h.raw, h.cookie)).collect::<Vec<_>>(),
			))
		});
		let Some((sink, hosts)) = retired else {
			return;
		};
		// Clearing a tap calls nothing back, so every handle read above is still registered.
		for (raw, cookie) in hosts {
			// SAFETY: `raw` is a handle `attach_host` registered, live until `detach_host`.
			unsafe { set_tap(raw, cookie, false) };
		}
		drop(sink);
	}
}

/// Install the tap on each Host in `cookies` that is still registered. Installing replays the Host's active
/// sessions into the sink, and a sink may release a Host, so each handle is read from the registry just
/// before its own call.
fn install_tap(cookies: impl IntoIterator<Item = usize>) {
	for cookie in cookies {
		let raw = STATE.with(|state| state.borrow().host(cookie).map(|h| h.raw));
		if let Some(raw) = raw {
			// SAFETY: `raw` is a handle `attach_host` registered and `detach_host` has not removed, read with no
			// callback since.
			unsafe { set_tap(raw, cookie, true) };
		}
	}
}

/// Install this module's tap on one Host, or clear it. Nobody waits on the
/// result, so a Host that refuses the change gets the refusal on its own
/// failure record.
///
/// # Safety
/// `raw` is a live Host handle registered under `cookie`.
unsafe fn set_tap(raw: *mut ffi::GlowcapHost, cookie: usize, install: bool) {
	let callback: Option<unsafe extern "C" fn(*mut c_void, *const ffi::GlowcapTraceEvent)> =
		if install { Some(on_ffi_event) } else { None };
	// SAFETY: the caller keeps `raw` live; `on_ffi_event` matches the callback signature, and `cookie` is an integer
	// ctx the callback never dereferences and a cleared tap never reads.
	let code = unsafe { ffi::glowcap_host_set_trace(raw, callback, cookie as *mut c_void) };
	if let Err(error) = crate::host::check_host(code) {
		report_callback_failure(cookie, "trace-tap", error);
	}
}

/// Binding-internal: a Host reports its raw pointer and its own key
/// designator at construction so an installed trace covers it, and a trace
/// installed later finds it.
pub(crate) fn attach_host(
	raw: *mut ffi::GlowcapHost,
	designator: String,
	context: Rc<crate::ContextInner>,
	diagnostic_id: u64,
) {
	let install = STATE.with(|state| {
		let mut state = state.borrow_mut();
		let cookie = state.register(raw, designator, context, diagnostic_id);
		state.sink.is_some().then_some(cookie)
	});
	install_tap(install);
}

/// Binding-internal: a released Host leaves the registry. The core dropped
/// its own sink row with the host, so no FFI call is needed.
pub(crate) fn detach_host(raw: *mut ffi::GlowcapHost) {
	// A late TLS owner can release Host after TraceState::drop has removed
	// every FFI callback. No registry row remains to retire in that case.
	let _ = STATE.try_with(|state| {
		state.borrow_mut().hosts.retain(|h| h.raw != raw);
	});
}

#[cfg(test)]
mod tests;
