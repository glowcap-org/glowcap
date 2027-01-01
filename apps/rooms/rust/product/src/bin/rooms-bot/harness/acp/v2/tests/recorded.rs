//! Turns recorded from `codex-acp` 2.15.0 and `claude-agent-acp` 0.117.1,
//! read as the relay passes them on: every update as the adapter wrote it
//! but its echoes, in whose place the agent writes its own.
use super::*;

const EDIT: &str = include_str!("../../../../../../../tests/bot_harness/acp/codex-acp-2.15.0.edit.jsonl");
const STEERED: &str = include_str!("../../../../../../../tests/bot_harness/acp/codex-acp-2.15.0.steered-turn.jsonl");
const TERMINAL: &str =
	include_str!("../../../../../../../tests/bot_harness/acp/codex-acp-2.15.0.terminal-output.jsonl");
const LISTING: &str = include_str!("../../../../../../../tests/bot_harness/acp/codex-acp-2.15.0.failed-listing.jsonl");
const COMMAND_AND_READ: &str =
	include_str!("../../../../../../../tests/bot_harness/acp/claude-agent-acp-0.117.1.command-and-read.jsonl");
const SUBAGENT: &str =
	include_str!("../../../../../../../tests/bot_harness/acp/claude-agent-acp-0.117.1.subagent.jsonl");
/// Codex's answer to `session/new`, which names the commands it offers.
const OPENED: &str = include_str!("../../../../../../../tests/bot_harness/acp/codex-acp-2.15.0.opened.jsonl");

/// What `signal` says, in a few words: a step by its act, the answer, or a
/// change to the thread.
pub(super) fn said(signal: &Signal) -> String {
	match signal {
		Signal::Step(Step { act, .. }) => match act {
			Act::Raw { name, .. } => format!("raw {name}"),
			Act::Begin { key, tool } => format!("begin {key} {tool:?}"),
			Act::End {
				key,
				failed,
				result,
				cut,
			} => format!("end {key} failed={failed} cut={cut} {result:?}"),
			Act::Prose(text) => format!("prose {text}"),
			other => format!("{other:?}"),
		},
		Signal::Final(text) => format!("final {text}"),
		Signal::Thread(change) => format!("thread {change:?}"),
		other => format!("{other:?}"),
	}
}

/// The client's reading of `recording`, a turn whose first prompt the run
/// inserted. `steer`, when given, is said once the first tool call is under
/// way, and the agent's echo of it is the adapter's next echo.
fn replay(recording: &str, steer: Option<&str>, mut receive: impl FnMut(Signal)) -> Run {
	let mut run = working(true);
	let mut steered = false;
	for line in recording.lines() {
		let recorded: Value = serde_json::from_str(line).unwrap();
		let Some(update) = recorded.pointer("/params/update") else {
			continue;
		};
		if matches!(
			update["sessionUpdate"].as_str(),
			Some("user_message" | "user_message_chunk")
		) {
			if steered {
				run.inserted(3, "u2");
			}
			continue;
		}
		let (signals, _) = run.update(update.clone());
		for signal in signals {
			receive(signal);
		}
		if let Some(words) = steer
			&& !steered
			&& update["status"] == "in_progress"
		{
			let lines = run.say(words);
			assert_eq!(lines[0]["params"]["delivery"], "steer");
			steered = true;
		}
	}
	run
}

fn replayed(recording: &str, steer: Option<&str>) -> (Run, Vec<String>) {
	let mut told = Vec::new();
	let run = replay(recording, steer, |signal| told.push(said(&signal)));
	(run, told)
}

/// Codex used across the recorded turns. Each usage report is the thread's
/// context.
const CONTEXT: &str = "thread Context(Some(Context { used: 105, size: 258400 }))";

#[test]
fn a_recorded_codex_summary_and_edit_reach_the_reader_once_in_order() {
	use crate::record::{Places, Record};
	use rooms_application::live::transcript::{Body, Content, Status};

	let places = Places {
		workdir: "/workspace".into(),
		home: "/bot".into(),
		inbox: None,
	};
	let mut record = Record::new(
		"Turn",
		"codex",
		("Change the greeting to hello, world.", None),
		places,
		Vec::new(),
	)
	.unwrap();
	let run = replay(EDIT, None, |signal| {
		if let Signal::Step(step) = signal {
			record.step(step, 1);
		}
	});
	assert!(run.client.settled());
	record.release_held(2);
	assert!(!record.unplaced().any());
	let [_, summary, edit, reply] = record.transcript().entries() else {
		panic!("unexpected transcript: {:?}", record.transcript().entries());
	};
	assert_eq!(summary.label.as_str(), "thought");
	assert_eq!(summary.content, Content::Body(Body::Text("Check the greeting".into())));
	assert_eq!(
		(edit.label.as_str(), edit.title.as_str(), edit.status),
		("edit", "greeting.txt", Status::Done)
	);
	assert_eq!(
		edit.content,
		Content::Body(Body::Diff {
			path: "/workspace/greeting.txt".into(),
			patch: "@@ -1 +1 @@\n-hello\n+hello, world\n".into(),
		})
	);
	assert_eq!(reply.content, Content::Body(Body::Text("Updated.".into())));
}

/// Words said while the command ran steer the work, and the turn is one
/// command and its answer, with no row for Codex's terminal or cursor.
#[test]
fn a_recorded_codex_turn_is_one_command_and_its_answer() {
	let (run, told) = replayed(
		STEERED,
		Some("When that finishes, also add the word BANANA at the very end of your reply."),
	);
	assert_eq!(
		told,
		[
			"begin call_stub_3 Run { command: \"sleep 12\" }",
			"end call_stub_3 failed=false cut=false \"\"",
			CONTEXT,
			"prose SLEPT BANANA",
			CONTEXT,
			"final SLEPT BANANA",
		]
	);
	assert!(run.client.settled());
}

/// A command Codex runs in a terminal is one step whose result is what the
/// terminal wrote, its line ends as a terminal writes them read as plain
/// line ends.
#[test]
fn a_recorded_codex_command_ends_with_its_terminals_output() {
	let (run, told) = replayed(TERMINAL, None);
	assert_eq!(
		told,
		[
			"begin call_stub_3 Run { command: \"sleep 2; echo done-sleeping\" }",
			"end call_stub_3 failed=false cut=false \"done-sleeping\\n\"",
			CONTEXT,
			"prose PRINTED",
			CONTEXT,
			"final PRINTED",
		]
	);
	assert!(run.client.settled());
}

/// A command Codex classes as a listing ends failed with its output, which
/// the call carries as text. The listing names no file, so its title names
/// it.
#[test]
fn a_recorded_codex_listing_ends_failed_with_its_output() {
	let (run, told) = replayed(LISTING, None);
	assert_eq!(
		told,
		[
			"begin call_stub_3 Other { name: \"List files in 'nonexistent-path'\", input: \"\" }",
			"end call_stub_3 failed=true cut=false \"one\\ntwo\\nls: cannot access '/nonexistent-path': No such file or directory\\n\"",
			CONTEXT,
			"prose PRINTED",
			CONTEXT,
			"final PRINTED",
		]
	);
	assert!(run.client.settled());
}

/// Claude Code names each call before it has written the call's input, with
/// a placeholder title such as "Terminal". Each step begins once the call's
/// own next update says the command it runs or the file it reads, in the
/// order the calls began, and the command's result is what its terminal
/// wrote.
#[test]
fn a_recorded_claude_turn_names_each_call_by_what_it_does() {
	let (run, told) = replayed(COMMAND_AND_READ, None);
	let steps: Vec<&String> = told.iter().filter(|said| !said.starts_with("thread ")).collect();
	assert_eq!(
		steps,
		[
			"begin toolu_01MC3gHjN5cQzJCJrwiSiTK7 Run { command: \"cat /etc/hostname\" }",
			"end toolu_01MC3gHjN5cQzJCJrwiSiTK7 failed=false cut=false \"bot-host\"",
			"begin toolu_011ErEgfJfJeWBQTMjSHVGMh Read { path: \"/etc/hostname\" }",
			"end toolu_011ErEgfJfJeWBQTMjSHVGMh failed=false cut=false \"1\\tbot-host\"",
			"prose RAN READ",
			"final RAN READ",
		]
	);
	assert!(run.client.settled());
}

/// Claude Code hands a task to a subagent with no call of its own: it
/// announces the subagent, messages it the task, and the subagent works in a
/// session of its own and messages back its answer. The turn shows one step
/// for the subagent, its calls within that step, and the parent's own words
/// as the answer. Nothing of the subagent's session settings, state, or words
/// reaches the turn.
#[test]
fn a_recorded_claude_subagent_shows_its_calls_within_one_step() {
	let mut run = working(true);
	let mut told = Vec::new();
	let mut parent = None;
	for line in SUBAGENT.lines() {
		let recorded: Value = serde_json::from_str(line).unwrap();
		let (Some(session), Some(update)) = (
			recorded.pointer("/params/sessionId").and_then(Value::as_str),
			recorded.pointer("/params/update"),
		) else {
			continue;
		};
		let parent = parent.get_or_insert_with(|| session.to_owned());
		if update["sessionUpdate"] == "user_message" {
			continue;
		}
		let (signals, _) = if session == parent {
			run.update(update.clone())
		} else {
			run.update_in(session, update.clone())
		};
		assert!(
			session == parent || !signals.iter().any(|signal| matches!(signal, Signal::Thread(_))),
			"a subagent's line changed the thread: {line}"
		);
		told.extend(signals.iter().map(|signal| match signal {
			Signal::Step(Step {
				within: Some(within), ..
			}) => format!("in {within}: {}", said(signal)),
			signal => said(signal),
		}));
	}
	let steps: Vec<&String> = told.iter().filter(|said| !said.starts_with("thread ")).collect();
	const CHILD: &str = "a10cdd072e15cbb9e";
	let task = "Do exactly these two steps: 1) Run `cat /etc/hostname` using the Bash tool. 2) Read the file \
		/etc/os-release using the Read tool (not Bash). Then report the hostname and the OS name (the NAME or \
		PRETTY_NAME value from os-release). Keep the report brief.";
	let answer = "I ran both steps:\n\n- **Hostname:** `a1b2c3d4e5f6`\n- **OS:** Debian GNU/Linux 13 (trixie). \
		That is the PRETTY_NAME value; NAME is \"Debian GNU/Linux\".";
	// The file the subagent read, as the step's Debug form writes it.
	let release = r#"1\tPRETTY_NAME=\"Debian GNU/Linux 13 (trixie)\"\n2\tNAME=\"Debian GNU/Linux\""#;
	let read = format!("in {CHILD}: end {CHILD}/toolu_01WpgemAi6FwfezTp9cmvWX9 failed=false cut=false ");
	assert!(
		steps[4].starts_with(&read) && steps[4].contains(release),
		"{}",
		steps[4]
	);
	assert_eq!(
		[0, 1, 2, 3, 5].map(|at| steps[at].as_str()),
		[
			format!(
				"begin {CHILD} Agent {{ name: Some(\"Report hostname and OS\"), summary: Some(\"general-purpose\"), \
				task: {task:?} }}"
			),
			format!(
				"in {CHILD}: begin {CHILD}/toolu_01DzsiVeiZnu6a8BNfQSWFpT Run {{ command: \"cat /etc/hostname\" }}"
			),
			format!("in {CHILD}: end {CHILD}/toolu_01DzsiVeiZnu6a8BNfQSWFpT failed=false cut=false \"a1b2c3d4e5f6\""),
			format!("in {CHILD}: begin {CHILD}/toolu_01WpgemAi6FwfezTp9cmvWX9 Read {{ path: \"/etc/os-release\" }}"),
			format!("end {CHILD} failed=false cut=false {answer:?}"),
		]
		.each_ref()
		.map(String::as_str),
	);
	let final_answer =
		"final The subagent reported that the hostname is `a1b2c3d4e5f6` and the OS is Debian GNU/Linux 13 (trixie).";
	assert_eq!(steps.last().map(|said| said.as_str()), Some(final_answer));
	assert!(
		steps[6..steps.len() - 1].iter().all(|said| said.starts_with("prose ")),
		"only the parent's words follow: {steps:?}"
	);
	assert!(run.client.settled());
}

/// The commands each signal of `signals` offers the thread, by name.
fn offered(signals: &[Signal]) -> Vec<Vec<String>> {
	signals
		.iter()
		.filter_map(|signal| match signal {
			Signal::Thread(Change::Commands(commands)) => {
				Some(commands.iter().map(|command| command.name.clone()).collect())
			}
			_ => None,
		})
		.collect()
}

/// Codex names the commands it offers in its answer that opens the session,
/// and that answer reports them to the thread, but for the two whose
/// descriptions run past the thread's bound. An answer that names none
/// reports that the thread offers none, so a resumed thread keeps no list of
/// an earlier process, unless the adapter listed its commands while the
/// resume waited for its answer.
#[test]
fn the_answer_that_opens_a_session_reports_the_commands_it_names() {
	let recorded: Value = serde_json::from_str(OPENED).unwrap();
	let (mut run, _) = Run::open(setup());
	run.respond(0, initialized(false));
	let (signals, _) = run.respond(1, recorded["result"].clone());
	assert_eq!(
		offered(&signals),
		[[
			"plan",
			"mcp",
			"skills",
			"status",
			"review",
			"review-branch",
			"review-commit",
			"compact",
			"goal",
			"rename",
			"logout",
			"$create-statusline",
			"$review-agent",
			"$skill-creator",
			"$skill-installer",
		]]
	);

	let (mut run, _) = Run::open(Setup {
		resume: Some(testing::resume(OLD)),
		..setup()
	});
	run.respond(0, initialized(false));
	let (signals, _) = run.respond(1, json!({}));
	assert_eq!(
		signals,
		[
			Signal::Session(OLD.into()),
			Signal::Thread(Change::Commands(Vec::new()))
		]
	);

	let (mut run, _) = Run::open(Setup {
		resume: Some(testing::resume(OLD)),
		..setup()
	});
	run.respond(0, initialized(false));
	let listed = json!({"sessionUpdate": "available_commands_update",
		"availableCommands": [{"name": "review", "description": "Review the workspace"}]});
	let (signals, _) = run.update(listed);
	assert_eq!(offered(&signals), [["review"]]);
	let (signals, _) = run.respond(1, json!({}));
	assert_eq!(signals, [Signal::Session(OLD.into())], "the list heard stands");
}
