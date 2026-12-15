//! Turns recorded from `codex-acp` 2.15.0 and `claude-agent-acp` 0.117.1,
//! read as the relay passes them on: every update as the adapter wrote it
//! but its echoes, in whose place the agent writes its own.
use super::*;

const STEERED: &str = include_str!("../../../../../../../tests/bot_harness/acp/codex-acp-2.15.0.steered-turn.jsonl");
const TERMINAL: &str =
	include_str!("../../../../../../../tests/bot_harness/acp/codex-acp-2.15.0.terminal-output.jsonl");
const LISTING: &str = include_str!("../../../../../../../tests/bot_harness/acp/codex-acp-2.15.0.failed-listing.jsonl");
const COMMAND_AND_READ: &str =
	include_str!("../../../../../../../tests/bot_harness/acp/claude-agent-acp-0.117.1.command-and-read.jsonl");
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
fn replayed(recording: &str, steer: Option<&str>) -> (Run, Vec<String>) {
	let mut run = working(true);
	let mut told = Vec::new();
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
		told.extend(signals.iter().map(said));
		if let Some(words) = steer
			&& !steered
			&& update["status"] == "in_progress"
		{
			let lines = run.say(words);
			assert_eq!(lines[0]["params"]["delivery"], "steer");
			steered = true;
		}
	}
	(run, told)
}

/// Codex used across the recorded turns. Each usage report is the thread's
/// context.
const CONTEXT: &str = "thread Context(Context { used: 105, size: 258400 })";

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
