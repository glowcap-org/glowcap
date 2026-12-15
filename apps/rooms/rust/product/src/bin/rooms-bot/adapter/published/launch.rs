//! What one agent's module tells the relay of its published adapter: how the
//! adapter runs and opens its session, which of its settings and commands a
//! reader of the session is offered, and how its requests and failures read
//! as the client reads them.
use crate::bot::harness::{Prepare, acp::rpc, lines::str_at};
use serde_json::Value;
use std::ffi::OsString;

/// How one agent's published adapter runs and opens its session, which the
/// agent's own module builds from the adapter's options.
#[derive(Debug)]
pub struct Launch {
	/// The adapter's program: a name found on `PATH`, or a path.
	pub program: OsString,
	/// Variables the adapter runs with beside the bot's adapter's own.
	pub env: Vec<(OsString, OsString)>,
	/// Directory work the adapter needs before it starts.
	pub prepare: Vec<Prepare>,
	/// The value of the session's `mode` setting, which the request asks for
	/// and the answer must report as current.
	pub mode: &'static str,
	/// What the operator can do when the answer does not report `mode` as
	/// current, as one sentence.
	pub withheld: &'static str,
	/// The session request's `_meta`, for what the adapter takes nowhere
	/// else.
	pub meta: Option<Value>,
	/// Whether the session is given the client's MCP servers.
	pub servers: bool,
	/// How the agent's module rewrites an `elicitation/create` request's
	/// params on their way to the client, so the form reads as the adapter
	/// means it where its schema alone does not say.
	pub forms: Option<fn(&mut Value)>,
	/// How the agent's module reads the class of a failed prompt or turn, as
	/// the `kind` a client reads, from the adapter's internal error.
	pub failures: Option<fn(&Value) -> Option<&'static str>>,
	/// Whether the run offers none of the adapter's commands, which the
	/// adapter serves whatever the agent's own settings allow, and not its
	/// `agent` setting, which selects an agent with tools of its own.
	pub confined: bool,
}

/// The `configId` of the setting that holds an adapter's permission mode.
pub(super) const MODE: &str = "mode";

/// The `configId` of the setting that selects an adapter's agent.
pub(super) const AGENT: &str = "agent";

/// Why a confined session's agent cannot change.
pub const NO_AGENT: &str = "this run keeps the agent it opened with, because another agent brings tools of its own";

/// What the operator can do when an adapter does not report the mode a
/// launch asks for and the launch knows no other cause.
pub const UPDATE_THE_ADAPTER: &str = "Update the adapter to a version that offers this mode";

/// Why a session's permission mode cannot change once it opens.
pub const MODE_IS_THE_OPERATORS: &str =
	"the bot's operator sets the permission mode with --permission, so the session cannot change it";

/// Why a session cannot open when its answer reports a mode other than the
/// one asked, ending with what the operator can do.
pub(super) fn unconfirmed(asked: &str, reported: Option<&str>, withheld: &str) -> String {
	let reported = reported.map_or_else(|| "no mode".to_owned(), |mode| format!("mode {mode}"));
	format!("the session asked for mode {asked}, and the adapter reports {reported}. {withheld}")
}

/// The settings `options` reports without those no reader of the session is
/// offered: the permission mode, and a `confined` launch's agent.
pub(super) fn offered(options: Value, confined: bool) -> Value {
	let kept = |option: &Value| match str_at(option, "/configId") {
		Some(MODE) => false,
		Some(AGENT) => !confined,
		_ => true,
	};
	match options {
		Value::Array(options) => Value::Array(options.into_iter().filter(kept).collect()),
		other => other,
	}
}

impl Launch {
	/// Rewrite the `params` of the adapter's request `method` as the agent's
	/// module reads them.
	pub(super) fn ask(&self, method: &str, params: &mut Value) {
		if method == "elicitation/create"
			&& let Some(forms) = self.forms
		{
			forms(params);
		}
	}

	/// Write the class `failures` reads from an internal `error` as the
	/// `kind` in its `data`, which is added when the error has none. Other
	/// codes name their class themselves. A `data` that is no object is the
	/// adapter's own to keep, so that error stays without a kind.
	pub(super) fn classify(&self, error: &mut Value) {
		let Some(failures) = self.failures else {
			return;
		};
		if error.get("code").and_then(Value::as_i64) != Some(rpc::INTERNAL_ERROR) {
			return;
		}
		let Some(kind) = failures(error) else {
			return;
		};
		let Some(error) = error.as_object_mut() else {
			return;
		};
		let data = error.entry("data").or_insert(Value::Null);
		if data.is_null() {
			*data = Value::Object(Default::default());
		}
		if let Some(data) = data.as_object_mut() {
			data.insert("kind".into(), kind.into());
		}
	}
}
