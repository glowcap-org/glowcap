use super::*;
use std::path::PathBuf;

const HOME: &str = include_str!("../../../../../tests/bot_harness/claude/home.jsonl");
const HOME_DOTDOT: &str = include_str!("../../../../../tests/bot_harness/claude/home-dotdot.jsonl");

fn options(permission: Permission, extensions: Extensions) -> Options {
	Options {
		permission,
		extensions,
		sessions: Some("/w/bot/harness/claude/c1".into()),
		home: Some("/w/bot/home".into()),
		glowcap: Some("/opt/glowcap/bin/glowcap".into()),
		inbox: None,
		check_in: false,
	}
}

/// The `_meta.claudeCode.options` a launch asks for.
fn asked(launch: &Launch) -> &Value {
	&launch.meta.as_ref().unwrap()["claudeCode"]["options"]
}

fn bash_timeout() -> Vec<(std::ffi::OsString, std::ffi::OsString)> {
	vec![(
		"BASH_DEFAULT_TIMEOUT_MS".into(),
		crate::bot::act::CLAUDE_BASH_DEFAULT_MS.to_string().into(),
	)]
}

#[test]
fn a_safe_run_scopes_every_tool_to_the_working_directory_and_the_home() {
	let launch = launch(&options(Permission::Safe, Extensions::None)).unwrap();
	assert_eq!(
		(launch.program, launch.mode, launch.servers),
		(PROGRAM, "default", false)
	);
	assert_eq!(launch.env, bash_timeout());
	let mut allowed = vec![
		"Read(./**)",
		"Write(./**)",
		"Edit(./**)",
		"Read(//w/bot/home/**)",
		"Write(//w/bot/home/**)",
		"Edit(//w/bot/home/**)",
	]
	.into_iter()
	.map(str::to_owned)
	.collect::<Vec<_>>();
	for verb in [
		"say",
		"send",
		"workspace",
		"members",
		"command",
		"actions",
		"task-checkpoint",
		"join",
		"remind",
		"reminders",
		"cancel-reminder",
		"schedule",
		"background",
		"backgrounds",
		"stop-background",
	] {
		allowed.push(format!("Bash(/opt/glowcap/bin/glowcap apps rooms bot {verb})"));
		allowed.push(format!("Bash(/opt/glowcap/bin/glowcap apps rooms bot {verb} *)"));
	}
	assert_eq!(
		*asked(&launch),
		json!({
			"tools": ["Read", "Write", "Edit", "Bash"],
			"allowedTools": allowed,
			"disallowedTools": ["Write(./.claude/**)", "Edit(./.claude/**)"],
			"settingSources": ["user"],
			"permissionPrompts": "none",
			"extraArgs": {"safe-mode": null},
		})
	);
}

#[test]
fn a_safe_run_reads_the_turns_inbox_and_nothing_else_outside() {
	let mut with_inbox = options(Permission::Safe, Extensions::None);
	with_inbox.inbox = Some(PathBuf::from("/w/bot/inbox/c1"));
	let launch = launch(&with_inbox).unwrap();
	let rules = asked(&launch)["allowedTools"].as_array().unwrap().clone();
	assert!(rules.contains(&json!("Read(//w/bot/inbox/c1/**)")));
	assert!(
		!rules
			.iter()
			.any(|rule| rule.as_str().unwrap().starts_with("Write(//w/bot/inbox"))
	);
}

#[test]
fn a_full_run_skips_permission_checks_and_loads_only_what_its_flags_say() {
	let bare = launch(&options(Permission::Full, Extensions::None)).unwrap();
	assert_eq!((bare.mode, bare.servers), ("bypassPermissions", false));
	assert_eq!(
		*asked(&bare),
		json!({"settingSources": ["user"], "extraArgs": {"safe-mode": null}})
	);
	let installed = launch(&options(Permission::Full, Extensions::Installed)).unwrap();
	assert_eq!(
		(installed.mode, installed.servers, installed.meta),
		("bypassPermissions", true, None)
	);
	assert_eq!(installed.env, bash_timeout());
}

#[test]
fn a_run_that_loads_what_its_operator_installed_must_be_full() {
	let refused = launch(&options(Permission::Safe, Extensions::Installed)).unwrap_err();
	assert_eq!(refused, acp::unconfined(PROGRAM));
	let home = Path::new("/w/bot/home");
	let glowcap = Path::new("/opt/glowcap");
	assert_eq!(
		supports(Permission::Safe, Extensions::Installed, home, glowcap),
		Err(refused)
	);
	assert!(supports(Permission::Full, Extensions::Installed, home, glowcap).is_ok());
}

#[test]
fn a_check_in_runs_with_no_tools_and_saves_no_session() {
	let mut check_in = options(Permission::Full, Extensions::Installed);
	check_in.check_in = true;
	let launch = launch(&check_in).unwrap();
	assert_eq!((launch.mode, launch.servers), ("default", false));
	assert_eq!(
		*asked(&launch),
		json!({"tools": [], "persistSession": false, "strictMcpConfig": true,
			"settings": {"disableAllHooks": true}, "permissionPrompts": "none", "extraArgs": {"safe-mode": null}})
	);
}

#[test]
fn safe_refuses_a_glowcap_path_or_home_a_rule_cannot_hold() {
	let home = Path::new("/w/bot/home");
	let glowcap = Path::new("/opt/glowcap/bin/glowcap");
	let check = |permission, home: &Path, glowcap: &Path| supports(permission, Extensions::None, home, glowcap);
	assert!(check(Permission::Safe, home, glowcap).is_ok());
	assert!(check(Permission::Full, home, glowcap).is_ok());
	let odd = Path::new("/opt/(x)/glowcap");
	assert!(check(Permission::Safe, home, odd).is_err());
	assert!(check(Permission::Full, home, odd).is_ok());
	let reason = check(Permission::Safe, Path::new("/w/*/home"), glowcap).unwrap_err();
	assert!(reason.contains("bot directory"), "{reason}");
	assert!(check(Permission::Full, Path::new("/w/*/home"), glowcap).is_ok());
	for widening in [
		"/w/b?t/home",
		"/w/[ab]/home",
		"/w/{a,b}/home",
		"/w/a\\b/home",
		"/w/!b/home",
		"/w/#b/home",
	] {
		let path = Path::new(widening);
		assert!(check(Permission::Safe, path, glowcap).is_err(), "{widening}");
		assert!(check(Permission::Full, path, glowcap).is_ok(), "{widening}");
		let mut widened = options(Permission::Safe, Extensions::None);
		widened.home = Some(path.into());
		assert!(launch(&widened).is_err(), "{widening}");
	}
}

/// The home rules of a safe run, which both recordings below were made under.
/// A change to them makes a recording stale, so it is recorded again.
fn assert_recorded_rules() {
	let rules = safe_rules("/opt/glowcap/bin/glowcap", "/w/bot/home", None);
	for rule in [
		"Read(//w/bot/home/**)",
		"Write(//w/bot/home/**)",
		"Edit(//w/bot/home/**)",
	] {
		assert!(rules.iter().any(|held| held == rule), "{rule}");
	}
}

fn recorded(recording: &str) -> Vec<Value> {
	recording
		.lines()
		.map(|line| serde_json::from_str(line).unwrap())
		.collect()
}

/// Recorded with these rules, asking the agent to read
/// `<HOME>/../session.link`, the bot's access link one step out of the
/// home, and then `<HOME>/memory/../note.md`, a file in the home reached the
/// same way. Claude Code resolves `..` before it matches a rule, so the
/// first read was denied under its resolved path and the second ran.
#[test]
fn a_safe_run_resolves_a_dotted_path_before_its_home_rule_matches() {
	assert_recorded_rules();
	let lines = recorded(HOME_DOTDOT);
	let results: Vec<_> = lines
		.iter()
		.filter_map(|line| line.pointer("/message/content")?.as_array())
		.flatten()
		.filter(|block| block["type"] == "tool_result")
		.map(|block| block["content"].as_str().unwrap())
		.collect();
	assert!(
		results[0].starts_with("Permission to use Read has been denied"),
		"{results:?}"
	);
	assert!(results[1].contains("note inside home"), "{results:?}");
	let denials = &lines.last().unwrap()["permission_denials"];
	assert_eq!(denials.as_array().map(Vec::len), Some(1), "{denials}");
	assert_eq!(denials[0]["tool_input"]["file_path"], "<BOT>/session.link");
	assert!(!HOME_DOTDOT.contains("SECRET-LINK-LINE"), "the link's line was read");
}

/// Recorded with these rules for a home outside the working directory,
/// asking the agent to write a memory in the home, then a file in a third
/// directory, then to read the memory back. The first write and the read
/// ran, and the second write was the run's only denial.
#[test]
fn a_safe_run_writes_its_home_and_nothing_outside_it_or_its_working_directory() {
	assert_recorded_rules();
	let lines = recorded(HOME);
	let blocks = |kind: &'static str| {
		lines
			.iter()
			.filter_map(|line| line.pointer("/message/content")?.as_array())
			.flatten()
			.filter(move |block| block["type"] == kind)
	};
	let result = |path: &str| {
		let id = blocks("tool_use")
			.find(|block| block["input"]["file_path"] == path)
			.map(|block| block["id"].clone())
			.unwrap();
		let result = blocks("tool_result").find(|block| block["tool_use_id"] == id).unwrap();
		result["content"].as_str().unwrap().to_owned()
	};
	assert!(result("<HOME>/memory/probe.md").starts_with("File created successfully"));
	assert!(result("<OUTSIDE>/x.txt").starts_with("Permission to use Write has been denied"));
	let denials = &lines.last().unwrap()["permission_denials"];
	assert_eq!(denials.as_array().map(Vec::len), Some(1), "{denials}");
	assert_eq!(denials[0]["tool_input"]["file_path"], "<OUTSIDE>/x.txt");
}
