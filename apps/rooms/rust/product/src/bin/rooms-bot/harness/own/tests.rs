use super::*;
use crate::bot::harness::{Extensions, Permission, lines::words, lookup};

const SESSION: &str = "01a1fcd4-8519-7681-b1e9-f3bdca4296f6";

fn turn(session: Option<&'static str>, check_in: bool) -> Turn<'static> {
	Turn {
		prompt: "hello",
		system: "be brief",
		session: session.map(|id| crate::bot::harness::Resume {
			id: id.into(),
			chosen: crate::bot::harness::Chosen::default(),
		}),
		workdir: Path::new("/w/bot/work/c1"),
		home: Path::new("/w/bot/home"),
		inbox: None,
		state: Path::new("/w/bot/harness/pi/c1"),
		model: Some("example/example-model"),
		effort: None,
		permission: Permission::Full,
		extensions: Extensions::None,
		check_in,
	}
}

/// Every agent runs the bot's own adapter with its plug, which keeps the
/// conversation's sessions in its state directory and holds the run to the
/// options on its command line. The session and the model travel in the
/// thread, never on a command line.
#[test]
fn a_turn_runs_the_bots_own_adapter_with_the_plug_its_name_gives() {
	for &plug in PlugName::ALL {
		let harness = lookup(plug.name(), Path::new("/opt/glowcap")).unwrap();
		assert_eq!(harness.name(), plug.name());
		assert_eq!(harness.program(), plug.program());
		let invocation = harness.invocation(&turn(Some(SESSION), false));
		assert_eq!(invocation.program, std::env::current_exe().unwrap());
		assert_eq!(
			words(&invocation),
			[
				"adapter",
				plug.name(),
				"--permission",
				"full",
				"--extensions",
				"none",
				"--sessions",
				"/w/bot/harness/pi/c1",
				"--home",
				"/w/bot/home",
				"--glowcap",
				"/opt/glowcap",
			]
		);
		assert_eq!(
			invocation.prepare,
			[Prepare::Dir("/w/bot/harness/pi/c1".into())],
			"the plug prepares what its agent needs itself"
		);
		assert_eq!(invocation.resume.as_deref(), Some(SESSION));
		let Invocation { prompt, mut thread, .. } = invocation;
		assert_eq!(prompt, "hello");
		let opened = thread.open("m1", &prompt);
		assert!(opened[0].contains("\"protocolVersion\":2"), "{opened:?}");
	}
}

/// A check-in asks the adapter for one on its command line, so the plug
/// opens a fresh session with no tools and nothing saved. Only the plugs
/// whose agents can hold that run one.
#[test]
fn a_check_in_runs_through_the_plugs_that_can_hold_one() {
	for &plug in PlugName::ALL {
		let harness = lookup(plug.name(), Path::new("/opt/glowcap")).unwrap();
		let holds_one = !matches!(plug, PlugName::Codex | PlugName::External);
		assert_eq!(harness.checks_in(), holds_one, "{}", plug.name());
		let invocation = harness.invocation(&turn(None, true));
		assert!(words(&invocation).iter().any(|arg| arg == "--check-in"));
		assert!(invocation.resume.is_none());
	}
}

/// What a plug cannot hold is refused before the bot serves, in the plug's
/// words, and a home ACP cannot carry is refused for every plug.
#[test]
fn a_run_a_plug_cannot_hold_is_refused_before_any_turn() {
	let glowcap = Path::new("/opt/glowcap");
	let home = Path::new("/w/bot/home");
	let asked = |permission, extensions| Requested {
		permission,
		extensions,
		shared_session: false,
		model: None,
		effort: None,
	};
	let supports = |name, permission, extensions| {
		lookup(name, glowcap)
			.unwrap()
			.supports(asked(permission, extensions), home)
	};
	for name in ["claude", "codex", "pi"] {
		assert!(
			supports(name, Permission::Full, Extensions::Installed).is_ok(),
			"{name}"
		);
	}
	for name in ["claude", "codex", "pi"] {
		let refused = supports(name, Permission::Safe, Extensions::Installed).unwrap_err();
		assert!(refused.contains("--permission full"), "{name}: {refused}");
	}
	let refused = supports("claude", Permission::Safe, Extensions::Installed).unwrap_err();
	assert!(refused.contains("--extensions none"), "{refused}");
	// The scripted agent loads nothing, so it holds every run.
	for permission in [Permission::Safe, Permission::Full] {
		for extensions in [Extensions::None, Extensions::Installed] {
			assert_eq!(supports("scripted", permission, extensions), Ok(()));
		}
	}
	use std::os::unix::ffi::OsStrExt;
	let binary = Path::new(std::ffi::OsStr::from_bytes(b"/bot/\xff"));
	for &plug in PlugName::ALL {
		let harness = lookup(plug.name(), glowcap).unwrap();
		assert!(
			harness
				.supports(asked(Permission::Full, Extensions::Installed), binary)
				.is_err()
		);
	}
}

/// A failed adapter reads as the reason it wrote last, past the chatter its
/// agent wrote before, and a signal or a status with no line of the
/// adapter's reads as an agent's exit.
#[test]
fn an_adapters_failure_reads_as_the_reason_it_wrote_last() {
	let exit = super::adapter_exit;
	let chatter = "[idle-compaction] skip: context 23961 tokens is below the threshold\n";
	let tail = format!("{chatter}{ERROR_LINE_PREFIX}the agent was ended by a signal\n\n");
	let crash = |detail: &str| Some((FailureKind::Crash, detail.to_owned()));
	assert_eq!(exit(Some(1), &tail), crash("the agent was ended by a signal"));
	assert_eq!(exit(Some(0), &tail), None);
	assert_eq!(exit(None, &tail), crash("the agent was ended by a signal"));
	assert_eq!(
		exit(Some(2), chatter),
		crash(&lines::exit_detail(Some(2), chatter)),
		"a tail without the adapter's line reads as the agent's"
	);
}
