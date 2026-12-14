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
use crate::bot::harness::{Extensions, Permission, Prepare};
use std::path::PathBuf;

/// The program of the adapter, found on `PATH`.
pub const PROGRAM: &str = "codex-acp";

/// The mode that runs every command without asking and outside any sandbox.
const FULL_ACCESS: &str = "agent-full-access";

/// Why a safe run is refused.
const UNCONFINED: &str = "Codex cannot be held to its working directory, because its sandbox confines writes but \
	not reads. Use --permission full, in a container or as a separate user if the machine matters";

/// Why a run that loads nothing installed cannot start.
const NO_SIGN_IN: &str = "the Codex sign-in cannot be found. Set HOME or CODEX_HOME";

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
	if options.check_in {
		return Err("Codex runs no scheduled check-in".into());
	}
	let mut launch = Launch {
		program: PROGRAM,
		env: vec![("INITIAL_AGENT_MODE".into(), FULL_ACCESS.into())],
		prepare: Vec::new(),
		mode: FULL_ACCESS,
		withheld: UPDATE_THE_ADAPTER,
		meta: None,
		servers: true,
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

	#[test]
	fn a_safe_run_and_a_check_in_are_refused() {
		for extensions in [Extensions::None, Extensions::Installed] {
			let refused = launch(&options(Permission::Safe, extensions), None).unwrap_err();
			assert_eq!(refused, UNCONFINED);
			assert_eq!(supports(Permission::Safe, extensions), Err(UNCONFINED.into()));
		}
		let mut check_in = options(Permission::Full, Extensions::Installed);
		check_in.check_in = true;
		assert!(launch(&check_in, None).is_err());
	}
}
