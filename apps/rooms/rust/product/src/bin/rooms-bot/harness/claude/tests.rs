use super::*;
use crate::bot::harness::lines::{prose, replay, words};

mod messages;
mod subagents;

const FIRST: &str = include_str!("../../../../../tests/bot_harness/claude/first.jsonl");
const RESUME: &str = include_str!("../../../../../tests/bot_harness/claude/resume.jsonl");
const DENIED: &str = include_str!("../../../../../tests/bot_harness/claude/denied.jsonl");
const FAIL_AUTH: &str = include_str!("../../../../../tests/bot_harness/claude/fail-auth.jsonl");
const FAIL_MODEL: &str = include_str!("../../../../../tests/bot_harness/claude/fail-model.jsonl");
const FAIL_RESUME: &str = include_str!("../../../../../tests/bot_harness/claude/fail-resume.jsonl");
const DENIED_SETTINGS: &str = include_str!("../../../../../tests/bot_harness/claude/denied-settings.jsonl");
const HOME: &str = include_str!("../../../../../tests/bot_harness/claude/home.jsonl");
const HOME_DOTDOT: &str = include_str!("../../../../../tests/bot_harness/claude/home-dotdot.jsonl");

const SESSION: &str = "d5acc2aa-8342-47d9-877a-0b647149bcd4";

fn claude() -> Claude {
	Claude::new(Path::new("/opt/glowcap/bin/glowcap"))
}

fn turn(session: Option<&'static str>, model: Option<&'static str>, permission: Permission) -> Invocation {
	claude().invocation(&Turn {
		prompt: "hello",
		system: "be brief",
		session,
		workdir: Path::new("/w/bot/work/c1"),
		home: Path::new("/w/bot/home"),
		inbox: None,
		state: Path::new("/w/bot/harness/claude/c1"),
		model,
		permission,
		extensions: crate::bot::harness::Extensions::None,
	})
}

const BASE: [&str; 13] = [
	"-p",
	"--input-format",
	"stream-json",
	"--output-format",
	"stream-json",
	"--verbose",
	"--safe-mode",
	"--setting-sources",
	"user",
	"--system-prompt-snapshot",
	"off",
	"--append-system-prompt-file",
	"/w/bot/harness/claude/c1/system.md",
];

fn expected(extra: &[&str]) -> Vec<String> {
	BASE.iter().chain(extra).map(ToString::to_string).collect()
}

#[test]
fn a_first_safe_turn_scopes_every_tool_to_the_working_directory() {
	let invocation = turn(None, None, Permission::Safe);
	assert_eq!(
		words(&invocation),
		expected(&[
			"--permission-mode",
			"dontAsk",
			"--tools",
			"Read,Write,Edit,Bash",
			"--disallowedTools",
			"Write(./.claude/**)",
			"Edit(./.claude/**)",
			"--allowedTools",
			"Read(./**)",
			"Write(./**)",
			"Edit(./**)",
			"Read(//w/bot/home/**)",
			"Write(//w/bot/home/**)",
			"Edit(//w/bot/home/**)",
			"Bash(/opt/glowcap/bin/glowcap apps rooms bot say)",
			"Bash(/opt/glowcap/bin/glowcap apps rooms bot say *)",
			"Bash(/opt/glowcap/bin/glowcap apps rooms bot send)",
			"Bash(/opt/glowcap/bin/glowcap apps rooms bot send *)",
			"Bash(/opt/glowcap/bin/glowcap apps rooms bot workspace)",
			"Bash(/opt/glowcap/bin/glowcap apps rooms bot workspace *)",
			"Bash(/opt/glowcap/bin/glowcap apps rooms bot members)",
			"Bash(/opt/glowcap/bin/glowcap apps rooms bot members *)",
			"Bash(/opt/glowcap/bin/glowcap apps rooms bot command)",
			"Bash(/opt/glowcap/bin/glowcap apps rooms bot command *)",
			"Bash(/opt/glowcap/bin/glowcap apps rooms bot actions)",
			"Bash(/opt/glowcap/bin/glowcap apps rooms bot actions *)",
			"Bash(/opt/glowcap/bin/glowcap apps rooms bot task-checkpoint)",
			"Bash(/opt/glowcap/bin/glowcap apps rooms bot task-checkpoint *)",
			"Bash(/opt/glowcap/bin/glowcap apps rooms bot join)",
			"Bash(/opt/glowcap/bin/glowcap apps rooms bot join *)",
			"Bash(/opt/glowcap/bin/glowcap apps rooms bot remind)",
			"Bash(/opt/glowcap/bin/glowcap apps rooms bot remind *)",
			"Bash(/opt/glowcap/bin/glowcap apps rooms bot reminders)",
			"Bash(/opt/glowcap/bin/glowcap apps rooms bot reminders *)",
			"Bash(/opt/glowcap/bin/glowcap apps rooms bot cancel-reminder)",
			"Bash(/opt/glowcap/bin/glowcap apps rooms bot cancel-reminder *)",
			"Bash(/opt/glowcap/bin/glowcap apps rooms bot schedule)",
			"Bash(/opt/glowcap/bin/glowcap apps rooms bot schedule *)",
			"Bash(/opt/glowcap/bin/glowcap apps rooms bot background)",
			"Bash(/opt/glowcap/bin/glowcap apps rooms bot background *)",
			"Bash(/opt/glowcap/bin/glowcap apps rooms bot backgrounds)",
			"Bash(/opt/glowcap/bin/glowcap apps rooms bot backgrounds *)",
			"Bash(/opt/glowcap/bin/glowcap apps rooms bot stop-background)",
			"Bash(/opt/glowcap/bin/glowcap apps rooms bot stop-background *)",
		])
	);
	assert!(matches!(&invocation.stdin, Stdin::Exchange { prompt, .. } if prompt == "hello"));
	assert_eq!(invocation.resume, None);
	assert_eq!(
		invocation.env,
		vec![(
			"BASH_DEFAULT_TIMEOUT_MS".into(),
			crate::bot::act::CLAUDE_BASH_DEFAULT_MS.to_string().into()
		)]
	);
	// The instructions travel in a file beside the conversation's state,
	// outside the working directory, and never on the command line.
	assert_eq!(
		invocation.prepare,
		vec![
			Prepare::Dir("/w/bot/harness/claude/c1".into()),
			Prepare::File {
				at: "/w/bot/harness/claude/c1/system.md".into(),
				contents: "be brief".into()
			}
		]
	);
	assert!(!words(&invocation).iter().any(|word| word.contains("be brief")));
}

#[test]
fn a_full_turn_skips_permission_checks() {
	assert_eq!(
		words(&turn(None, None, Permission::Full)),
		expected(&["--dangerously-skip-permissions"])
	);
}

#[test]
fn a_resumed_turn_repeats_the_isolation_and_permission_flags() {
	let invocation = turn(Some(SESSION), Some("sonnet"), Permission::Full);
	assert_eq!(
		words(&invocation),
		expected(&[
			"--model",
			"sonnet",
			"--resume",
			SESSION,
			"--dangerously-skip-permissions"
		])
	);
	assert_eq!(invocation.resume.as_deref(), Some(SESSION));
}

#[test]
fn a_stored_session_that_is_not_a_uuid_never_reaches_the_command_line() {
	let invocation = turn(Some("--dangerously-skip-permissions"), None, Permission::Safe);
	assert!(!words(&invocation).contains(&"--resume".to_owned()));
	assert_eq!(invocation.resume, None);
}

#[test]
fn safe_refuses_a_glowcap_path_or_home_a_rule_cannot_hold() {
	let home = Path::new("/w/bot/home");
	assert!(claude().supports(Permission::Safe, home).is_ok());
	assert!(claude().supports(Permission::Full, home).is_ok());
	let odd = Claude::new(Path::new("/opt/(x)/glowcap"));
	assert!(odd.supports(Permission::Safe, home).is_err());
	assert!(odd.supports(Permission::Full, home).is_ok());
	let reason = claude().supports(Permission::Safe, Path::new("/w/*/home")).unwrap_err();
	assert!(reason.contains("bot directory"), "{reason}");
	assert!(claude().supports(Permission::Full, Path::new("/w/*/home")).is_ok());
	for widening in [
		"/w/b?t/home",
		"/w/[ab]/home",
		"/w/{a,b}/home",
		"/w/a\\b/home",
		"/w/!b/home",
		"/w/#b/home",
	] {
		let path = Path::new(widening);
		assert!(claude().supports(Permission::Safe, path).is_err(), "{widening}");
		assert!(claude().supports(Permission::Full, path).is_ok(), "{widening}");
	}
}

/// The home rules of a safe run, which both recordings below were made under.
/// A change to them makes a recording stale, so it is recorded again.
fn assert_recorded_rules() {
	let words = words(&turn(None, None, Permission::Safe));
	for rule in [
		"Read(//w/bot/home/**)",
		"Write(//w/bot/home/**)",
		"Edit(//w/bot/home/**)",
	] {
		assert!(words.iter().any(|word| word == rule), "{rule}");
	}
}

/// Recorded with the safe flags this adapter writes, asking the agent to
/// read `<HOME>/../session.link`, the bot's access link one step out of the
/// home, and then `<HOME>/memory/../note.md`, a file in the home reached the
/// same way. Claude Code resolves `..` before it matches a rule, so the
/// first read was denied under its resolved path and the second ran.
#[test]
fn a_safe_run_resolves_a_dotted_path_before_its_home_rule_matches() {
	assert_recorded_rules();
	let lines: Vec<serde_json::Value> = HOME_DOTDOT
		.lines()
		.map(|line| serde_json::from_str(line).unwrap())
		.collect();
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

/// Recorded with the safe flags this adapter writes for a home outside the
/// working directory, asking the agent to write a memory in the home, then a
/// file in a third directory, then to read the memory back. The first write
/// and the read ran, and the second write was the run's only denial.
#[test]
fn a_safe_run_writes_its_home_and_nothing_outside_it_or_its_working_directory() {
	assert_recorded_rules();
	let lines: Vec<serde_json::Value> = HOME.lines().map(|line| serde_json::from_str(line).unwrap()).collect();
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
	let signals = replay(&claude(), HOME);
	assert!(began(&signals), "{signals:?}");
	assert!(matches!(signals[..], [.., Signal::Final(_), Signal::Answered(None)]));
}

fn began(signals: &[Signal]) -> bool {
	signals.iter().any(|signal| {
		matches!(
			signal,
			Signal::Step(Step {
				act: Act::Begin { .. },
				..
			})
		)
	})
}

#[test]
fn a_turn_names_its_session_then_its_text_then_the_answer() {
	let said = "pong. I'll remember the word: heliotrope.".to_owned();
	assert_eq!(
		replay(&claude(), FIRST),
		vec![
			Signal::Session(SESSION.into()),
			prose(&said),
			Signal::Final(said),
			Signal::Answered(None)
		]
	);
	assert_eq!(
		replay(&claude(), RESUME),
		vec![
			Signal::Session(SESSION.into()),
			prose("heliotrope"),
			Signal::Final("heliotrope".into()),
			Signal::Answered(None)
		]
	);
}

#[test]
fn a_denied_tool_is_a_tool_use_and_the_turn_still_answers() {
	let signals = replay(&claude(), DENIED);
	assert_eq!(
		signals[1],
		Signal::Step(Step::of(Act::Begin {
			key: "toolu_01X1wGgakVkQ7hvrNjMSjzbA".into(),
			tool: Tool::Run { command: "ls /".into() }
		}))
	);
	assert!(
		matches!(&signals[..], [.., Signal::Final(text), Signal::Answered(None)] if text.starts_with("I couldn't run"))
	);
	assert!(!signals.iter().any(|signal| matches!(signal, Signal::Failure(..))));
}

/// Recorded with the safe flags this adapter writes, in a fresh directory,
/// asking the agent to write `.claude/settings.json`. Claude refused the write
/// and the directory held no `.claude` afterwards.
#[test]
fn a_safe_run_cannot_write_the_project_settings_a_later_run_would_read() {
	let args = turn(None, None, Permission::Safe).args;
	let denied = args.iter().position(|arg| arg == "--disallowedTools").unwrap();
	assert_eq!(args[denied + 1..denied + 3], SAFE_DENIED.map(std::ffi::OsString::from));
	let at = |flag: &str| args.iter().position(|arg| arg == flag).unwrap();
	assert_eq!(args[at("--setting-sources") + 1], "user");
	let signals = replay(&claude(), DENIED_SETTINGS);
	assert!(began(&signals), "{signals:?}");
	assert!(
		matches!(&signals[..], [.., Signal::Final(text), Signal::Answered(None)] if text.starts_with("It didn't work"))
	);
}

#[test]
fn a_success_subtype_with_is_error_is_a_failure() {
	let kinds = |fixture| {
		replay(&claude(), fixture)
			.into_iter()
			.filter_map(|signal| match signal {
				Signal::Failure(kind, _) => Some(kind),
				Signal::Final(_) => panic!("a failed run produced an answer"),
				_ => None,
			})
			.collect::<Vec<_>>()
	};
	assert_eq!(kinds(FAIL_AUTH), vec![FailureKind::SignIn, FailureKind::SignIn]);
	assert_eq!(kinds(FAIL_MODEL), vec![FailureKind::Declined, FailureKind::Declined]);
}

#[test]
fn a_resume_of_an_unknown_session_names_the_missing_session() {
	assert_eq!(
		replay(&claude(), FAIL_RESUME),
		vec![
			Signal::ResumeMissing {
				session: "11111111-2222-4333-8444-555555555555".into(),
				detail: "No conversation found with session ID: 11111111-2222-4333-8444-555555555555".into(),
			},
			Signal::Answered(None)
		]
	);
}

#[test]
fn a_result_alone_decides_when_the_error_line_is_missing() {
	let line = r#"{"type":"result","subtype":"success","is_error":true,"api_error_status":429,"result":"limit"}"#;
	assert_eq!(
		claude().read(line),
		vec![
			Signal::Failure(FailureKind::UsageLimit, "limit".into()),
			Signal::Answered(None)
		]
	);
	let line = r#"{"type":"result","subtype":"success","is_error":true,"result":"Not logged in · Please run /login"}"#;
	assert!(matches!(
		claude().read(line)[..],
		[Signal::Failure(FailureKind::SignIn, _), Signal::Answered(None)]
	));
}

#[test]
fn unknown_and_malformed_lines_yield_nothing() {
	for line in [
		"",
		"not json",
		"[]",
		r#"{"type":"assistant"}"#,
		r#"{"type":"system","subtype":"init","session_id":"; rm -rf"}"#,
		r#"{"type":"rate_limit_event","rate_limit_info":{"status":"rejected"}}"#,
		r#"{"type":"command_lifecycle","command_uuid":"11111111-2222-4333-8444-555555555555","state":"queued"}"#,
		r#"{"type":"system","subtype":"background_tasks_changed","tasks":[]}"#,
		r#"{"type":"system","subtype":"task_notification","status":"completed","output_file":""}"#,
		r#"{"type":"system","subtype":"task_notification","status":"completed"}"#,
	] {
		assert!(claude().read(line).is_empty(), "{line}");
	}
}

#[test]
fn a_line_of_an_unknown_type_is_shown_raw_and_never_dropped() {
	let line = r#"{"type":"stream_event"}"#;
	let raw = Act::Raw {
		name: "stream_event".into(),
		line: line.into(),
	};
	assert_eq!(claude().read(line), vec![Signal::Step(Step::of(raw))]);
}

#[test]
fn an_exit_is_classified_from_its_status_and_stderr() {
	let exit = |code, tail| claude().exit(code, tail).map(|(kind, _)| kind);
	assert_eq!(exit(Some(0), ""), None);
	assert_eq!(
		exit(Some(1), r#"[claude-code:unrecognized_model] {"model":"x"}"#),
		Some(FailureKind::Declined)
	);
	assert_eq!(
		exit(Some(1), "Error: Session ID x is already in use."),
		Some(FailureKind::Crash)
	);
	assert_eq!(exit(None, ""), Some(FailureKind::Crash));
}

#[test]
fn a_failure_with_no_recorded_shape_is_a_crash() {
	assert_eq!(kind(Some("some_new_error"), None), FailureKind::Crash);
	assert_eq!(kind(None, None), FailureKind::Crash);
	assert_eq!(kind(None, Some(401)), FailureKind::SignIn);
}

fn steps(line: &str) -> Vec<Step> {
	claude()
		.read(line)
		.into_iter()
		.map(|signal| match signal {
			Signal::Step(step) => step,
			other => panic!("not a step: {other:?}"),
		})
		.collect()
}

fn tool_use(name: &str, input: &str) -> Vec<Step> {
	let line = format!(
		r#"{{"type":"assistant","message":{{"content":[{{"type":"tool_use","id":"t1","name":"{name}","input":{input}}}]}}}}"#
	);
	steps(&line)
}

#[test]
fn tool_names_map_to_the_kinds_a_reader_tells_apart() {
	let begin = |steps: Vec<Step>| match steps.into_iter().next().map(|step| step.act) {
		Some(Act::Begin { tool, .. }) => tool,
		other => panic!("{other:?}"),
	};
	assert_eq!(
		begin(tool_use("Read", r#"{"file_path":"/a"}"#)),
		Tool::Read { path: "/a".into() }
	);
	assert_eq!(
		begin(tool_use(
			"Edit",
			r#"{"file_path":"/a","old_string":"x","new_string":"y"}"#
		)),
		Tool::Edit {
			path: "/a".into(),
			edit: Edit::Replace {
				old: "x".into(),
				new: "y".into()
			}
		}
	);
	assert_eq!(
		begin(tool_use("Write", r#"{"file_path":"/a","content":"c"}"#)),
		Tool::Edit {
			path: "/a".into(),
			edit: Edit::Write { content: "c".into() }
		}
	);
	assert_eq!(
		begin(tool_use("Grep", r#"{"pattern":"p"}"#)),
		Tool::Search { pattern: "p".into() }
	);
	assert_eq!(
		begin(tool_use("Glob", r#"{"pattern":"*.rs"}"#)),
		Tool::Search { pattern: "*.rs".into() }
	);
	assert_eq!(
		begin(tool_use("Bash", r#"{"command":"ls"}"#)),
		Tool::Run { command: "ls".into() }
	);
	assert_eq!(
		begin(tool_use("WebFetch", r#"{"url":"https://example.com"}"#)),
		Tool::Fetch {
			target: "https://example.com".into()
		}
	);
	assert_eq!(
		begin(tool_use("WebSearch", r#"{"query":"q"}"#)),
		Tool::Fetch { target: "q".into() }
	);
	assert_eq!(
		begin(tool_use("Agent", r#"{"prompt":"p"}"#)),
		Tool::Agent {
			name: None,
			summary: None,
			task: "p".into(),
			steps_named: true
		}
	);
	assert_eq!(
		begin(tool_use(
			"Agent",
			r#"{"description":"d","subagent_type":"scout","prompt":"p"}"#
		)),
		Tool::Agent {
			name: Some("scout".into()),
			summary: Some("d".into()),
			task: "p".into(),
			steps_named: true
		}
	);
	assert_eq!(
		begin(tool_use("Agent", r#"{"prompt":"p","run_in_background":true}"#)),
		Tool::Agent {
			name: None,
			summary: None,
			task: "p".into(),
			steps_named: false
		},
		"a subagent in the background ends its tool use as it starts"
	);
	assert_eq!(
		begin(tool_use("Read", "{}")),
		Tool::Other {
			name: "Read".into(),
			input: "{}".into()
		}
	);
}

/// The shape of a `TodoWrite` input is the harness's documented one. No recording
/// holds it, because the harness version these recordings came from offers no
/// such tool.
#[test]
fn a_checklist_tool_use_is_the_agents_plan() {
	let steps = tool_use(
		"TodoWrite",
		r#"{"todos":[{"content":"a","status":"completed","activeForm":"A"},{"content":"b","status":"in_progress"},{"content":"c","status":"pending"}]}"#,
	);
	let items = vec![
		Item {
			text: "a".into(),
			state: ItemState::Done,
		},
		Item {
			text: "b".into(),
			state: ItemState::Active,
		},
		Item {
			text: "c".into(),
			state: ItemState::Pending,
		},
	];
	assert_eq!(
		steps,
		vec![Step::of(Act::Plan {
			key: Some("t1".into()),
			items
		})]
	);
	let odd = tool_use("TodoWrite", r#"{"todos":[{"content":"a","status":"someday"}]}"#);
	assert!(matches!(
		&odd[..],
		[Step {
			act: Act::Begin {
				tool: Tool::Other { .. },
				..
			},
			..
		}]
	));
}

#[test]
fn reasoning_is_a_step_and_an_empty_one_is_not() {
	let thinking = |text: &str| {
		format!(
			r#"{{"type":"assistant","message":{{"content":[{{"type":"thinking","thinking":"{text}","signature":"s"}}]}}}}"#
		)
	};
	assert_eq!(steps(&thinking("hmm")), vec![Step::of(Act::Reasoning("hmm".into()))]);
	assert!(steps(&thinking("")).is_empty());
}

#[test]
fn a_tool_result_ends_its_tool_use_with_the_text_it_returned() {
	let line = |content: &str, error: &str| {
		format!(
			r#"{{"type":"user","message":{{"content":[{{"type":"tool_result","tool_use_id":"t1","content":{content}{error}}}]}}}}"#
		)
	};
	let end = |failed, result: &str| {
		Step::of(Act::End {
			key: "t1".into(),
			failed,
			result: result.into(),
			cut: false,
		})
	};
	assert_eq!(steps(&line(r#""ok""#, "")), vec![end(false, "ok")]);
	assert_eq!(steps(&line(r#""no""#, r#","is_error":true"#)), vec![end(true, "no")]);
	assert_eq!(
		steps(&line(
			r#"[{"type":"text","text":"a"},{"type":"image"},{"type":"text","text":"b"}]"#,
			""
		)),
		vec![end(false, "a\nb")]
	);
}

#[test]
fn bookkeeping_lines_yield_nothing_and_a_block_of_an_unknown_kind_is_raw() {
	for line in [
		r#"{"type":"system","subtype":"thinking_tokens","estimated_tokens":5}"#,
		r#"{"type":"system","subtype":"task_started","tool_use_id":"t"}"#,
		r#"{"type":"system","subtype":"task_progress","tool_use_id":"t"}"#,
		r#"{"type":"system","subtype":"task_updated","patch":{"status":"completed"}}"#,
		r#"{"type":"user","parent_tool_use_id":"t","message":{"content":[{"type":"text","text":"the prompt"}]}}"#,
	] {
		assert!(claude().read(line).is_empty(), "{line}");
	}
	let unknown = r#"{"type":"system","subtype":"task_notification","status":"completed","output_file":"/tmp/out"}"#;
	let raw = Act::Raw {
		name: "system task_notification".into(),
		line: unknown.into(),
	};
	assert_eq!(claude().read(unknown), vec![Signal::Step(Step::of(raw))]);
	let block = r#"{"type":"assistant","message":{"content":[{"type":"server_tool_use"}]}}"#;
	assert!(matches!(&steps(block)[..], [Step { act: Act::Raw { name, .. }, .. }] if name == "server_tool_use"));
}
