//! The trace registry's own rules, without a live session.
use super::*;

#[test]
fn an_old_uninstall_cannot_disable_its_replacement() {
	let uninstall_old = enable_trace(Box::new(|_| {}), None);
	let uninstall_current = enable_trace(Box::new(|_| {}), None);
	uninstall_old();
	STATE.with(|state| assert!(state.borrow().sink.is_some()));
	uninstall_current();
	STATE.with(|state| assert!(state.borrow().sink.is_none()));
}

/// What a sink captured may touch the registry when it drops.
struct Reenter;

impl Drop for Reenter {
	fn drop(&mut self) {
		set_trace_label(None);
	}
}

fn reentering_sink() -> TraceSink {
	let captured = Reenter;
	Box::new(move |_| {
		let _ = &captured;
	})
}

#[test]
fn a_retired_sink_drops_outside_the_registry() {
	let uninstall_replaced = enable_trace(reentering_sink(), None);
	let uninstall = enable_trace(reentering_sink(), None);
	uninstall_replaced();
	uninstall();
	STATE.with(|state| assert!(state.borrow().sink.is_none()));
}

#[test]
fn trace_cookies_wrap_past_zero_and_live_hosts() {
	let mut state = TraceState {
		sink: None,
		installation: None,
		self_label: None,
		t0: Instant::now(),
		hosts: Vec::new(),
		next_cookie: 1,
	};
	let context = Rc::new(crate::ContextInner::new().unwrap());
	let register =
		|state: &mut TraceState, id| state.register(std::ptr::null_mut(), String::new(), Rc::clone(&context), id);
	assert_eq!(register(&mut state, 10), 1);
	state.next_cookie = usize::MAX;
	assert_eq!(register(&mut state, 11), usize::MAX);
	assert_eq!(register(&mut state, 12), 2);
	assert_eq!(state.host(1).unwrap().diagnostic_id, 10);
	assert_eq!(state.host(usize::MAX).unwrap().diagnostic_id, 11);
	assert_eq!(state.host(2).unwrap().diagnostic_id, 12);
	assert!(state.host(0).is_none());
	state.hosts.clear();
}

#[test]
fn malformed_ffi_trace_is_contained_and_reported() {
	let context = Rc::new(crate::ContextInner::new().unwrap());
	let cookie = STATE.with(|state| {
		let mut state = state.borrow_mut();
		state.sink = Some(Rc::new(|_| {}));
		state.register(std::ptr::null_mut(), "test".into(), Rc::clone(&context), 17)
	});
	// SAFETY: `GlowcapTraceEvent` is a plain C struct of integers and null pointers; all-zero is a valid value.
	let mut event: ffi::GlowcapTraceEvent = unsafe { core::mem::zeroed() };
	event.kind = u32::MAX;
	// SAFETY: `event` is a live local borrowed for the call, which the callback only reads; `cookie` is the integer
	// ctx it expects, never dereferenced.
	unsafe { on_ffi_event(cookie as *mut c_void, &event) };
	let failure = context.next_failure().unwrap().expect("decoder failure is retained");
	assert_eq!(failure.operation, "trace.decode");
	assert_eq!(failure.scope, crate::FailureScope::Host);
	assert_eq!(failure.scope_id, 17);
	assert!(failure.primary_message.contains("unknown trace event kind"));
	STATE.with(|state| {
		let mut state = state.borrow_mut();
		state.sink = None;
		state.hosts.retain(|host| host.cookie != cookie);
	});
}
