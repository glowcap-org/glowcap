//! Codex, run through its published adapter. Codex's sandbox confines
//! writes but not reads, so only a full run is held, in the adapter's mode
//! with full access. A run that loads nothing installed gets its own
//! `CODEX_HOME` holding only a link to the operator's sign-in, which drops
//! the operator's configuration, instruction files, hooks, and MCP servers.
//! A run that loads what its operator installed uses the operator's own
//! home. Codex takes the bot's instructions after its own and runs no
//! scheduled check-in, because its adapter cannot replace them.
use super::{
	Options,
	published::{Launch, UPDATE_THE_ADAPTER},
};
use crate::bot::harness::{Extensions, Permission, Prepare, acp::status_kind};
use serde_json::Value;
use std::path::PathBuf;

/// The program of the adapter, found on `PATH`.
pub const PROGRAM: &str = "codex-acp";

/// The mode that runs every command without asking and outside any sandbox.
const FULL_ACCESS: &str = "agent-full-access";

/// Why a safe run is refused.
const UNCONFINED: &str = "Codex cannot be held to its working directory, because its sandbox confines writes but \
	not reads. Use --permission full, in a container or as a separate user if the machine matters";

/// Why a scheduled check-in is refused.
pub const NO_CHECK_IN: &str =
	"Codex runs no scheduled check-in, because its adapter cannot replace Codex's own instructions";

/// Why a run that loads nothing installed cannot start.
const NO_SIGN_IN: &str = "the Codex sign-in cannot be found. Set HOME or CODEX_HOME";

/// What Codex says when its own service fails inside.
const HIGH_DEMAND: &str = "We’re currently experiencing high demand, which may cause temporary errors.";

/// The class a client reads of a turn the adapter failed with an internal
/// `error`, from its message, because Codex's adapter gives no `data`. The
/// first `status` a number follows names a model service's answer: 403 is a
/// policy refusal, and any 4xx past the classes every agent shares is an
/// invalid request. The adapter fails a 401 as a sign-in itself, so one that
/// arrives here has no class. Codex's sentence for its service's own failure
/// is an overload, and a stream that ended early is a lost connection.
pub fn failure_kind(error: &Value) -> Option<&'static str> {
	let message = error.get("message")?.as_str()?;
	if let Some(status) = status(message) {
		return match status {
			401 => None,
			403 => Some("policy"),
			status => status_kind(status).or_else(|| (400..500).contains(&status).then_some("invalid_request")),
		};
	}
	if message.contains(HIGH_DEMAND) {
		return Some("overloaded");
	}
	message
		.starts_with("stream disconnected before completion")
		.then_some("connection")
}

/// The number after the first `status` in `message` that one follows, past
/// an optional `:` and spaces.
fn status(message: &str) -> Option<u64> {
	message.match_indices("status").find_map(|(at, word)| {
		let rest = &message[at + word.len()..];
		let rest = rest.strip_prefix(':').unwrap_or(rest).trim_start_matches(' ');
		let digits = &rest[..rest.find(|c: char| !c.is_ascii_digit()).unwrap_or(rest.len())];
		digits.parse().ok()
	})
}

/// The operator's sign-in file, found the way Codex finds it: in
/// `CODEX_HOME`, else in `~/.codex`.
pub fn sign_in() -> Option<PathBuf> {
	let home = std::env::var_os("CODEX_HOME")
		.map(PathBuf::from)
		.or_else(|| std::env::var_os("HOME").map(|home| PathBuf::from(home).join(".codex")));
	home.map(|home| home.join("auth.json"))
}

/// Why Codex cannot hold a run with `permission` and `extensions`, and the
/// sign-in a run that loads nothing links when it can.
pub fn supports(permission: Permission, extensions: Extensions) -> Result<Option<PathBuf>, String> {
	if permission == Permission::Safe {
		return Err(UNCONFINED.into());
	}
	match extensions {
		Extensions::Installed => Ok(None),
		Extensions::None => sign_in()
			.filter(|auth| auth.exists())
			.map(Some)
			.ok_or_else(|| NO_SIGN_IN.into()),
	}
}

/// How Codex's adapter runs and opens a session with `options`, linking
/// the sign-in at `auth` into a run's own home, or why it cannot.
pub fn launch(options: &Options, auth: Option<PathBuf>) -> Result<Launch, String> {
	if options.permission == Permission::Safe {
		return Err(UNCONFINED.into());
	}
	let mut launch = Launch {
		program: PROGRAM,
		env: vec![("INITIAL_AGENT_MODE".into(), FULL_ACCESS.into())],
		prepare: Vec::new(),
		mode: FULL_ACCESS,
		withheld: UPDATE_THE_ADAPTER,
		meta: None,
		servers: true,
		forms: None,
		failures: Some(failure_kind),
		confined: false,
	};
	if options.extensions == Extensions::None {
		let home = options
			.sessions
			.clone()
			.ok_or("a run that loads nothing names its --sessions")?;
		let auth = auth.ok_or(NO_SIGN_IN)?;
		launch.prepare = vec![
			Prepare::Dir(home.clone()),
			Prepare::Link {
				target: auth,
				at: home.join("auth.json"),
			},
		];
		launch.env.push(("CODEX_HOME".into(), home.into()));
	}
	Ok(launch)
}

#[cfg(test)]
mod tests {
	use super::*;

	fn options(permission: Permission, extensions: Extensions) -> Options {
		Options {
			permission,
			extensions,
			sessions: Some("/w/bot/harness/codex/c1".into()),
			..Options::default()
		}
	}

	#[test]
	fn a_run_that_loads_nothing_gets_a_home_holding_only_the_sign_in() {
		let auth = PathBuf::from("/home/op/.codex/auth.json");
		let launch = launch(&options(Permission::Full, Extensions::None), Some(auth.clone())).unwrap();
		assert_eq!(
			(launch.program, launch.mode, launch.servers),
			(PROGRAM, FULL_ACCESS, true)
		);
		assert_eq!(
			launch.prepare,
			vec![
				Prepare::Dir("/w/bot/harness/codex/c1".into()),
				Prepare::Link {
					target: auth,
					at: "/w/bot/harness/codex/c1/auth.json".into(),
				},
			]
		);
		assert_eq!(
			launch.env,
			vec![
				("INITIAL_AGENT_MODE".into(), FULL_ACCESS.into()),
				("CODEX_HOME".into(), "/w/bot/harness/codex/c1".into()),
			]
		);
		let lost = super::launch(&options(Permission::Full, Extensions::None), None).unwrap_err();
		assert_eq!(lost, NO_SIGN_IN);
	}

	#[test]
	fn a_run_that_loads_what_its_operator_installed_keeps_the_operators_home() {
		let launch = launch(&options(Permission::Full, Extensions::Installed), None).unwrap();
		assert_eq!(launch.prepare, vec![]);
		assert_eq!(launch.env, vec![("INITIAL_AGENT_MODE".into(), FULL_ACCESS.into())]);
		assert_eq!(launch.meta, None);
	}

	/// Codex's adapter recorded failing a turn for a model service that
	/// answered 429, 503, 500, 400, 403, and 401, and for one it could not
	/// reach. Its sign-in failure carries the protocol's own code, which this
	/// class never reads.
	#[test]
	fn each_recorded_failure_reads_as_its_class() {
		let recorded = include_str!("../../../../tests/bot_harness/acp/codex-acp-2.15.0.failed-turns.jsonl");
		let classes: Vec<(i64, Option<&str>)> = recorded
			.lines()
			.map(|line| {
				let line: Value = serde_json::from_str(line).unwrap();
				let error = &line["params"]["update"]["error"];
				(error["code"].as_i64().unwrap(), failure_kind(error))
			})
			.collect();
		assert_eq!(
			classes,
			[
				(-32603, Some("rate_limited")),
				(-32603, Some("overloaded")),
				(-32603, Some("overloaded")),
				(-32603, None),
				(-32603, Some("policy")),
				(-32000, None),
				(-32603, Some("connection")),
			]
		);
	}

	/// The first `status` a number follows decides the class.
	#[test]
	fn a_status_in_the_message_names_the_class() {
		let read = |message: &str| failure_kind(&serde_json::json!({"code": -32603, "message": message}));
		let table = [
			("status: 429", Some("rate_limited")),
			("status 529", Some("overloaded")),
			("status 502", Some("provider_error")),
			("status 404", Some("invalid_request")),
			("status 401", None),
			("statuses 500, then status 429", Some("rate_limited")),
			("no status here", None),
		];
		for (message, class) in table {
			assert_eq!(read(message), class, "{message}");
		}
	}

	#[test]
	fn a_safe_run_is_refused() {
		for extensions in [Extensions::None, Extensions::Installed] {
			let refused = launch(&options(Permission::Safe, extensions), None).unwrap_err();
			assert_eq!(refused, UNCONFINED);
			assert_eq!(supports(Permission::Safe, extensions), Err(UNCONFINED.into()));
		}
	}
}
