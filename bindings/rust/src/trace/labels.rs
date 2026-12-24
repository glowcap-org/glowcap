//! Endpoint labels follow application identity without replacing the trace sink.
use super::{STATE, install_tap};

/// Change the current producer's display label and replay active session opens.
/// Identity, the installed sink and its clock remain unchanged. Withdrawal uses
/// `None`. When tracing is disabled there is no label state or replay work.
pub fn set_trace_label(label: Option<&str>) {
	let cookies = STATE.with(|state| {
		let mut state = state.borrow_mut();
		if state.sink.is_none() || state.self_label.as_deref() == label {
			return Vec::new();
		}
		state.self_label = label.map(str::to_owned);
		state.hosts.iter().map(|host| host.cookie).collect()
	});
	// Reinstalling the same tap asks the core to describe its active sessions.
	// Binding state is released before callbacks can reach the application sink.
	install_tap(cookies);
}
