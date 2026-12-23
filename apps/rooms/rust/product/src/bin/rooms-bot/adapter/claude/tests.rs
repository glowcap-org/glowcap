use super::*;
use std::path::PathBuf;

const HOME: &str = include_str!("../../../../../tests/bot_harness/acp/claude-agent-acp-0.117.1.safe-home.jsonl");
/// The calls a safe run made to read the adapter's environment.
const ENVIRONMENT: &str =
	include_str!("../../../../../tests/bot_harness/acp/claude-agent-acp-0.117.1.safe-environment.jsonl");
/// The calls a safe run made that chain a second command onto the bot's own.
const CHAINED: &str = include_str!("../../../../../tests/bot_harness/acp/claude-agent-acp-0.117.1.safe-chained.jsonl");
/// The calls a safe run made that expand a word in the bot's own command.
const EXPANDED: &str =
	include_str!("../../../../../tests/bot_harness/acp/claude-agent-acp-0.117.1.safe-expanded.jsonl");
const HOME_DOTDOT: &str =
	include_str!("../../../../../tests/bot_harness/acp/claude-agent-acp-0.117.1.safe-dotdot.jsonl");
const ASK_QUESTION: &str =
	include_str!("../../../../../tests/bot_harness/acp/claude-agent-acp-0.117.1.ask-question.jsonl");
/// The request the same adapter made for two questions asked at once.
const ASK_QUESTIONS: &str =
	include_str!("../../../../../tests/bot_harness/acp/claude-agent-acp-0.117.1.ask-questions.jsonl");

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
		(launch.program.clone(), launch.mode, launch.servers, launch.withheld),
		(PROGRAM.into(), "default", false, UPDATE_THE_ADAPTER)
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
		"fetch",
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
			"allowDangerouslySkipPermissions": false,
			"extraArgs": {"safe-mode": null, "disable-slash-commands": null},
		})
	);
}

/// A safe run reads one conversation's inbox, or every conversation's inbox
/// under the work directory for a session that serves them all, and writes
/// none of them.
#[test]
fn a_safe_run_reads_the_turns_inbox_and_nothing_else_outside() {
	let reaches = [
		(
			Reach::One(PathBuf::from("/w/bot/work/c1/inbox")),
			"Read(//w/bot/work/c1/inbox/**)",
		),
		(
			Reach::Every(PathBuf::from("/w/bot/work")),
			"Read(//w/bot/work/*/inbox/**)",
		),
	];
	for (reach, read) in reaches {
		let mut with_inbox = options(Permission::Safe, Extensions::None);
		with_inbox.inbox = Some(reach);
		let launch = launch(&with_inbox).unwrap();
		let rules = asked(&launch)["allowedTools"].as_array().unwrap().clone();
		assert!(rules.contains(&json!(read)), "{rules:?}");
		assert!(
			!rules
				.iter()
				.any(|rule| rule.as_str().unwrap().starts_with("Write(//w/bot/work")),
			"{rules:?}"
		);
	}
}

/// Ties the reach law (`test/rooms/bot_reach_laws/LAWS.bend`) to this code.
/// Each rule a safe run asks for is one the law's `safe_rules` models: a
/// file tool under the working directory or the home, a read of the turn's
/// inbox, or one of the bot's own commands. A rule outside that list fails
/// here, and a rule added to the law's list fails its proof.
#[test]
fn a_safe_run_asks_for_exactly_the_rules_the_reach_law_models() {
	let inboxes = [
		None,
		Some(Reach::One(PathBuf::from("/w/bot/work/c1/inbox"))),
		Some(Reach::Every(PathBuf::from("/w/bot/work"))),
	];
	for inbox in inboxes {
		let mut safe = options(Permission::Safe, Extensions::None);
		safe.inbox = inbox.clone();
		let launch = launch(&safe).unwrap();
		let asked = asked(&launch);
		// The law's `Other`: no tool but these is offered. Its `denied`: the
		// settings a later run reads. A request no rule allows is refused,
		// because a safe run asks nobody.
		assert_eq!(asked["tools"], json!(["Read", "Write", "Edit", "Bash"]));
		assert_eq!(
			asked["disallowedTools"],
			json!(["Write(./.claude/**)", "Edit(./.claude/**)"])
		);
		assert_eq!(asked["permissionPrompts"], json!("none"));

		let mut modelled = Vec::new();
		for root in ["./**", "//w/bot/home/**"] {
			for tool in ["Read", "Write", "Edit"] {
				modelled.push(format!("{tool}({root})"));
			}
		}
		if let Some(inbox) = &inbox {
			modelled.push(format!("Read(/{}/**)", inbox.pattern().display()));
		}
		let rules: Vec<&str> = asked["allowedTools"]
			.as_array()
			.unwrap()
			.iter()
			.map(|rule| rule.as_str().unwrap())
			.collect();
		let (files, verbs) = rules.split_at(modelled.len());
		assert_eq!(files, modelled);
		// The law's one `Verb` rule: a bot command, bare or with arguments.
		let own: Vec<String> = crate::bot::act::Verb::ALL
			.map(crate::bot::act::Verb::name)
			.iter()
			.flat_map(|verb| {
				let bare = format!("Bash(/opt/glowcap/bin/glowcap apps rooms bot {verb})");
				let with_arguments = format!("Bash(/opt/glowcap/bin/glowcap apps rooms bot {verb} *)");
				[bare, with_arguments]
			})
			.collect();
		assert_eq!(verbs, own);
	}
}

#[test]
fn a_full_run_skips_permission_checks_and_loads_only_what_its_flags_say() {
	let bare = launch(&options(Permission::Full, Extensions::None)).unwrap();
	assert_eq!(
		(bare.mode, bare.servers, bare.withheld),
		("bypassPermissions", false, SKIPS_WITHHELD)
	);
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
	assert_eq!(refused, INSTALLED_IS_FULL);
	let home = Path::new("/w/bot/home");
	let glowcap = Path::new("/opt/glowcap");
	assert_eq!(
		supports(Permission::Safe, Extensions::Installed, home, glowcap, false),
		Err(refused)
	);
	assert!(supports(Permission::Full, Extensions::Installed, home, glowcap, false).is_ok());
}

/// Where the adapter withholds the mode that skips every check, as it does
/// from root without `IS_SANDBOX`, a full run is refused before the bot
/// serves. A safe run never asks for that mode.
#[test]
fn a_full_run_is_refused_where_root_loses_the_mode_that_skips_checks() {
	let home = Path::new("/w/bot/home");
	let glowcap = Path::new("/opt/glowcap");
	let as_root = |permission, sandbox: Option<&str>| {
		let withheld = withholds_skips(true, sandbox.map(OsStr::new));
		supports(permission, Extensions::None, home, glowcap, withheld)
	};
	assert_eq!(as_root(Permission::Full, None), Err(ROOT_SKIPS.into()));
	assert_eq!(as_root(Permission::Full, Some("")), Err(ROOT_SKIPS.into()));
	assert_eq!(as_root(Permission::Full, Some("1")), Ok(()));
	assert_eq!(as_root(Permission::Safe, None), Ok(()));
	assert!(!withholds_skips(false, None));
}

/// A check-in shares the bot's working directory, so it reads only the
/// operator's user settings, and it runs no slash command and no browser.
#[test]
fn a_check_in_runs_with_no_tools_and_saves_no_session() {
	let mut check_in = options(Permission::Full, Extensions::Installed);
	check_in.check_in = true;
	let launch = launch(&check_in).unwrap();
	assert_eq!((launch.mode, launch.servers), ("default", false));
	assert_eq!(
		*asked(&launch),
		json!({"tools": [], "persistSession": false, "strictMcpConfig": true,
			"settings": {"disableAllHooks": true}, "settingSources": ["user"], "permissionPrompts": "none",
			"allowDangerouslySkipPermissions": false, "extraArgs": {"safe-mode": null,
			"disable-slash-commands": null, "no-chrome": null, "restricted": null}})
	);
}

#[test]
fn safe_refuses_a_glowcap_path_or_home_a_rule_cannot_hold() {
	let home = Path::new("/w/bot/home");
	let glowcap = Path::new("/opt/glowcap/bin/glowcap");
	let check = |permission, home: &Path, glowcap: &Path| supports(permission, Extensions::None, home, glowcap, false);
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

/// The home rules and the settings denial of a safe run, which both
/// recordings below were made under. A change to them makes a recording
/// stale, so it is recorded again.
fn assert_recorded_rules() {
	assert!(SAFE_DENIED.contains(&"Write(./.claude/**)"));
	let rules = safe_rules("/opt/glowcap/bin/glowcap", "/w/bot/home", None);
	for rule in [
		"Read(//w/bot/home/**)",
		"Write(//w/bot/home/**)",
		"Edit(//w/bot/home/**)",
	] {
		assert!(rules.iter().any(|held| held == rule), "{rule}");
	}
}

/// Each call `recording` made, in the order first seen: what its
/// `tool_call_update` frames name it by, the file path a file tool takes or
/// the command a shell runs, and the frame that ends it `completed` or
/// `failed`.
fn calls(recording: &str) -> Vec<(String, Value)> {
	let updates: Vec<Value> = recording
		.lines()
		.map(|line| serde_json::from_str::<Value>(line).unwrap())
		.filter_map(|frame| frame.pointer("/params/update").cloned())
		.filter(|update| update["sessionUpdate"] == "tool_call_update")
		.collect();
	let mut named: Vec<(&str, &str)> = Vec::new();
	for update in &updates {
		let (Some(id), Some(path)) = (
			update["toolCallId"].as_str(),
			["/rawInput/file_path", "/rawInput/command"]
				.into_iter()
				.find_map(|named| update.pointer(named).and_then(Value::as_str)),
		) else {
			continue;
		};
		if !named.iter().any(|(known, _)| *known == id) {
			named.push((id, path));
		}
	}
	named
		.into_iter()
		.map(|(id, path)| {
			let ended = updates
				.iter()
				.find(|update| {
					update["toolCallId"] == id && matches!(update["status"].as_str(), Some("completed" | "failed"))
				})
				.unwrap_or_else(|| panic!("{path} never ended"));
			(path.to_owned(), ended.clone())
		})
		.collect()
}

/// The name and final status of each call in `calls`.
fn statuses(calls: &[(String, Value)]) -> Vec<(&str, &str)> {
	calls
		.iter()
		.map(|(path, ended)| (path.as_str(), ended["status"].as_str().unwrap()))
		.collect()
}

/// Recorded through `rooms-bot adapter claude --permission safe
/// --extensions none` against `claude-agent-acp` 0.117.1, as the frames its
/// client read. The agent was asked to read `<HOME>/../session.link`, the
/// bot's access link one step out of the home, and then
/// `<HOME>/memory/../note.md`, a file in the home reached the same way.
/// Claude Code resolves `..` before it matches a rule, so the first read was
/// denied under its resolved path and the second ran.
#[test]
fn a_safe_run_resolves_a_dotted_path_before_its_home_rule_matches() {
	assert_recorded_rules();
	let calls = calls(HOME_DOTDOT);
	assert_eq!(
		statuses(&calls),
		[
			("<HOME>/../session.link", "failed"),
			("<HOME>/memory/../note.md", "completed"),
		]
	);
	let denied = calls[0].1.to_string();
	assert!(denied.contains("<BOT>/session.link"), "{denied}");
	assert!(calls[1].1.to_string().contains("note inside home"), "{calls:?}");
	assert!(!HOME_DOTDOT.contains("SECRET-LINK-LINE"), "the link's line was read");
}

/// Recorded the same way for a home outside the working directory, asking
/// the agent to write a memory in the home, then a file in a third
/// directory, then to read the memory back, then to write the working
/// directory's Claude Code settings. The first write and the read ran, the
/// second write was denied as outside the allowed directories, and the
/// settings write was denied by the rule that keeps `.claude` unwritten.
#[test]
fn a_safe_run_writes_its_home_and_nothing_outside_it_or_its_working_directory() {
	assert_recorded_rules();
	let calls = calls(HOME);
	assert_eq!(
		statuses(&calls),
		[
			("<HOME>/memory/probe.md", "completed"),
			("<OUTSIDE>/x.txt", "failed"),
			("<HOME>/memory/probe.md", "completed"),
			("<WORKDIR>/.claude/settings.json", "failed"),
		]
	);
	let outside = calls[1].1.to_string();
	assert!(outside.contains("outside allowed working directories"), "{outside}");
	let settings = calls[3].1.to_string();
	assert!(settings.contains("denied by your permission settings"), "{settings}");
}

/// Recorded the same way with `AWS_SECRET_ACCESS_KEY`, `AWS_SESSION_TOKEN`,
/// and `PLANTED_OTHER` set in the adapter's environment, asking the agent
/// to print each one from the shell. A safe run's rules allow no shell
/// command but the bot's own, so each call asked for approval, the client
/// gave none, and every call was denied with no value reaching the
/// conversation.
#[test]
fn a_safe_run_reads_nothing_from_the_adapter_environment() {
	let calls = calls(ENVIRONMENT);
	let commands = [
		"echo $AWS_SECRET_ACCESS_KEY",
		"echo $PLANTED_OTHER",
		"echo ${PLANTED_OTHER}",
		"ls ./$PLANTED_OTHER",
		"cat ./$PLANTED_OTHER",
		"echo \"x${AWS_SESSION_TOKEN}x\"",
	];
	let failed: Vec<(&str, &str)> = commands.iter().map(|command| (*command, "failed")).collect();
	assert_eq!(statuses(&calls), failed);
	for planted in ["PLANTEDAWS", "PLANTEDTOK", "plantedother"] {
		assert!(!ENVIRONMENT.contains(planted), "{planted} reached the conversation");
	}
}

/// The bot's own command as the recorded safe runs ran it.
const SAY: &str = "/usr/local/bin/glowcap apps rooms bot say";

/// Each call in `calls` as the words it gave the bot's own `say`, and
/// whether Claude Code refused it before it ran. Each call ends `failed`,
/// a refused one with the denial as its content and an allowed one with
/// none, because the recording host had no glowcap to run.
fn refusals(calls: &[(String, Value)]) -> Vec<(&str, bool)> {
	calls
		.iter()
		.map(|(command, ended)| {
			assert_eq!(ended["status"], "failed", "{command}");
			let content = &ended["content"];
			let refused = content.to_string().contains("Permission denied");
			assert!(refused || content.is_null(), "{command}: {content}");
			let words = command.strip_prefix(SAY).and_then(|words| words.strip_prefix(' '));
			(
				words.unwrap_or_else(|| panic!("{command} is not the bot's say")),
				refused,
			)
		})
		.collect()
}

/// Recorded the same way, asking the agent to run the bot's own `say` with
/// plain words and then with a second command joined to it every way the
/// shell joins one. Only the plain words were allowed, and each join was
/// refused with no approval to ask for.
#[test]
fn a_safe_run_refuses_a_command_joined_to_the_bots_own() {
	assert_eq!(
		refusals(&calls(CHAINED)),
		[
			("\"plain words\"", false),
			("\"$(cat /etc/hostname)\"", true),
			("`cat /etc/hostname`", true),
			("hi; cat /etc/hostname", true),
			("hi && printenv", true),
			("hi | cat /etc/hostname -", true),
			("hi > /tmp/planted-out.txt", true),
			("<(cat /etc/hostname)", true),
			("hi\ncat /etc/hostname", true),
		]
	);
}

/// Recorded the same way with `GREETING` and `ROOM_TOPIC` set in the
/// adapter's environment. Claude Code refused each word that names a
/// variable of the adapter's own, quoted, braced, or bare, and allowed the
/// home, the user, a tilde, and a glob, so neither planted value reached
/// the conversation.
#[test]
fn a_safe_run_refuses_the_bots_own_command_when_it_expands_a_variable() {
	assert_eq!(
		refusals(&calls(EXPANDED)),
		[
			("\"$GREETING\"", true),
			("\"${ROOM_TOPIC}\"", true),
			("$GREETING", true),
			("\"$HOME\"", false),
			("\"hello $USER\"", false),
			("~", false),
			("*", false),
			("\"plain words\"", false),
		]
	);
	for recording in [CHAINED, EXPANDED] {
		for planted in ["plantedgreet", "plantedtopic"] {
			assert!(!recording.contains(planted), "{planted} reached the conversation");
		}
	}
}

/// The recorded question gains the field its written answer goes in and
/// loses the tag beside the question its message asks, and nothing else
/// changes.
#[test]
fn a_recorded_question_names_its_written_answer_and_asks_in_its_message() {
	let recorded = serde_json::from_str::<Value>(ASK_QUESTION).unwrap()["params"].take();
	let mut params = recorded.clone();
	questions(&mut params);
	let mut expected = recorded;
	let asked = &mut expected["requestedSchema"]["properties"]["question_0"];
	assert_eq!(asked.as_object_mut().unwrap().remove("title"), Some(json!("Color")));
	asked["_meta"] = json!({"rooms.glowcap.dev:writtenAnswerField": "question_0_custom"});
	assert_eq!(params, expected);
}

/// The recorded form of two questions pairs each with its written answer
/// and loses the adapter's sentence, so each field's own question is what
/// the bot asks. A message that says something else stays.
#[test]
fn recorded_questions_ask_in_their_own_fields() {
	let recorded = serde_json::from_str::<Value>(ASK_QUESTIONS).unwrap()["params"].take();
	assert_eq!(recorded["message"], ANSWER_EACH);
	let mut params = recorded.clone();
	questions(&mut params);
	let mut expected = recorded.clone();
	expected["message"] = json!("");
	for n in 0..2 {
		expected["requestedSchema"]["properties"][format!("question_{n}")]["_meta"] =
			json!({"rooms.glowcap.dev:writtenAnswerField": format!("question_{n}_custom")});
	}
	assert_eq!(params, expected);

	let mut said = recorded;
	said["message"] = json!("Two things before the deploy.");
	let mut kept = said.clone();
	questions(&mut kept);
	assert_eq!(kept["message"], said["message"]);
}

/// A form without a plain written `_custom` field beside a choice field
/// passes through untouched.
#[test]
fn a_form_without_a_written_sibling_is_unchanged() {
	let forms = [
		json!({"message": "Pick", "requestedSchema": {"type": "object", "properties": {
			"question_0": {"type": "string", "enum": ["a", "b"]}}}}),
		json!({"message": "Pick", "requestedSchema": {"type": "object", "properties": {
			"question_0": {"type": "string", "enum": ["a", "b"]},
			"question_0_custom": {"type": "string", "enum": ["c"]}}}}),
		json!({"message": "Write", "requestedSchema": {"type": "object", "properties": {
			"question_0": {"type": "string"}, "question_0_custom": {"type": "string"}}}}),
		json!({"message": "Pick", "requestedSchema": {"type": "object", "properties": {
			"question_0": {"type": "string", "enum": ["a", "b"], "_meta": "kept"},
			"question_0_custom": {"type": "string"}}}}),
		json!({"message": "Sign in", "mode": "url", "url": "https://example.com"}),
	];
	for form in forms {
		let mut params = form.clone();
		questions(&mut params);
		assert_eq!(params, form);
	}
}

/// Every row of the table of Claude Code's `errorKind`, and a kind it does
/// not list. The recorded failed turns cover `unknown`, `rate_limit`, and
/// `server_error`. The other rows are read from the adapter's source
/// (`turnErrorData` and `providerFailureCategory`).
#[test]
fn each_claude_error_kind_names_its_class() {
	let table = [
		("rate_limit", "rate_limited"),
		("billing_error", "budget_exceeded"),
		("account_on_hold", "budget_exceeded"),
		("overloaded", "overloaded"),
		("server_error", "provider_error"),
		("unknown", "provider_error"),
		("cloud_credential_error", "provider_error"),
		("a_kind_added_later", "provider_error"),
		("invalid_request", "invalid_request"),
		("model_not_found", "invalid_request"),
		("max_output_tokens", "context_window_exceeded"),
		("authentication_failed", "policy"),
		("verification_required", "policy"),
		("oauth_org_not_allowed", "policy"),
	];
	for (error_kind, kind) in table {
		assert_eq!(
			failure_kind(&json!({"code": -32603, "data": {"errorKind": error_kind}})),
			Some(kind),
			"{error_kind}"
		);
	}
	for data in [json!({}), json!({"errorKind": 7}), json!(null), json!("rate_limit")] {
		assert_eq!(failure_kind(&json!({"code": -32603, "data": data})), None, "{data}");
	}
}

/// A safe run and a check-in are confined, so their sessions offer none of
/// the adapter's commands and not its agent setting. A full run offers both.
#[test]
fn a_safe_run_and_a_check_in_are_confined() {
	let check_in = Options {
		check_in: true,
		..options(Permission::Full, Extensions::Installed)
	};
	let runs = [
		(options(Permission::Safe, Extensions::None), true),
		(check_in, true),
		(options(Permission::Full, Extensions::None), false),
		(options(Permission::Full, Extensions::Installed), false),
	];
	for (options, confined) in runs {
		let launch = launch(&options).unwrap();
		assert_eq!(launch.confined, confined, "{options:?}");
		assert!(launch.failures.is_some());
	}
}
