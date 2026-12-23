//! A bot whose harness is an ACP adapter: one adapter process holds a
//! conversation's thread across turns, Stop cancels the turn and keeps the
//! process, the process closes its session when the bot lets it go, and
//! words said while it works are steered into the turn instead of waiting
//! for one of their own.
use super::feed::{calls, closed, hosted, hosting, lines, progress, transcripts};
use super::rig::{HARNESS, Rig, eventually, gone, logged_lines, recorded_pid};
use super::words;
use rooms_testing::scratch::Scratch;
use serde_json::{Value, json};

fn acp() -> Value {
	json!({"harness": [HARNESS], "permission": ["full"], "extensions": ["installed"]})
}

fn read(path: std::path::PathBuf) -> String {
	std::fs::read_to_string(path).unwrap_or_default()
}

/// The object a call `name` logged with `text`, once it is there.
fn object(rig: &Rig, name: &str, text: &str) -> u64 {
	eventually(name, || {
		let calls = rig.calls();
		let call = calls.iter().find(|call| call["call"] == name && call["text"] == text)?;
		call["base"].as_u64()
	})
}

/// Object `n`'s state once `ready` holds of it.
fn state(rig: &Rig, n: u64, ready: impl Fn(&Value) -> bool) -> Value {
	eventually("the hosted state", || Some(hosted(rig, n)).filter(|state| ready(state)))
}

/// The thread opens alone when the adapter starts, the turn's head links it
/// and it lists the turn back, it holds what the adapter reports, a reader's setting reaches the adapter
/// and comes back, and the thread ends with its process.
#[test]
fn a_thread_reports_its_agent_and_takes_a_setting() {
	let rig = hosting("bot-acp-thread");
	let bot = rig.serve(acp(), None);
	rig.direct(1, "c1", "reply:hi");
	rig.wait_for_cursor(1);
	let thread = object(&rig, "open", "thread");
	let transcript = transcripts(&rig)[0];
	let head = state(&rig, transcript, |state| !state["head"]["within"].is_null());
	let number = &head["head"]["within"]["reference"];
	object(
		&rig,
		"link",
		&format!("under={transcript} number={number} target={thread}"),
	);
	let listed = state(&rig, thread, |state| {
		state["turns"].as_array().is_some_and(|turns| !turns.is_empty())
	});
	assert_eq!(listed["turns"][0]["transcript"]["kind"], "transcript");
	// A direct line is named by its author's number and the one other member.
	assert_eq!(
		listed["turns"][0]["asked"],
		json!({"lines": {"lines": [{"id": 1, "from": "peer", "at": 1}]}})
	);
	let turn = &listed["turns"][0]["transcript"]["reference"];
	object(
		&rig,
		"link",
		&format!("under={thread} number={turn} target={transcript}"),
	);
	let said = state(&rig, thread, |state| !state["context"].is_null());
	assert_eq!(said["settings"][0]["value"]["choice"]["current"], "small");
	assert_eq!(said["commands"][0]["name"], "review");
	assert_eq!(said["context"], json!({"used": 250, "size": 1000}));
	let control = said["control"]["reference"].as_u64().unwrap();
	let settled = || -> Vec<Value> {
		rig.calls()
			.into_iter()
			.filter(|call| call["call"] == "settle")
			.collect()
	};
	for (at, value) in ["huge", "large"].into_iter().enumerate() {
		let set = json!({"id": "model", "value": value});
		std::fs::write(
			rig.rooms.join("control-calls"),
			format!("{thread} {control} set {set}\n"),
		)
		.unwrap();
		eventually("the call settled", || (settled().len() > at).then_some(()));
	}
	state(&rig, thread, |state| {
		state["settings"][0]["value"]["choice"]["current"] == "large"
	});
	let settled = settled();
	assert!(
		settled[0]["text"].as_str().unwrap().starts_with("set refused"),
		"{settled:?}"
	);
	assert_eq!(settled[1]["text"], "set done");
	assert_eq!(
		read(rig.workdir("c1").join("set.log")),
		"model \"large\"\n",
		"only an offered value reaches the adapter"
	);
	assert!(bot.stop().success());
	let ended: Vec<_> = rig
		.calls()
		.into_iter()
		.filter(|call| call["base"] == thread && matches!(call["call"].as_str(), Some("change" | "withdraw")))
		.map(|call| format!("{} {}", call["call"].as_str().unwrap(), call["text"].as_str().unwrap()))
		.collect();
	assert_eq!(
		ended[ended.len() - 2..],
		[r#"change {"end":"closed"}"#.to_owned(), "withdraw ".to_owned()],
		"the thread ends with its process"
	);
}

fn session(rig: &Rig, conversation: &str) -> String {
	let sessions: Value = serde_json::from_slice(&std::fs::read(rig.dir.join("sessions.json")).unwrap()).unwrap();
	sessions[HARNESS][conversation].as_str().unwrap().to_owned()
}

#[test]
fn the_next_acp_turn_runs_on_the_same_process_which_closes_with_the_bot() {
	let rig = Rig::new("bot-acp");
	let bot = rig.serve(acp(), None);
	rig.direct(1, "c1", "please steps:hello there");
	assert_eq!(rig.wait_for_replies(1)[0]["text"], "hello there");
	rig.wait_for_cursor(1);
	let workdir = rig.workdir("c1");
	assert_eq!(read(workdir.join("opened.txt")), "new");
	let session = session(&rig, "c1");

	rig.direct(2, "c1", "reply:again");
	assert_eq!(rig.wait_for_replies(2)[1]["text"], "again");
	rig.wait_for_cursor(2);
	assert_eq!(
		logged_lines(&workdir, "runs.log").len(),
		1,
		"the turn started a process"
	);
	assert_eq!(read(workdir.join("closed.log")), "", "the waiting session was closed");
	assert!(bot.stop().success(), "the bot exited with a failure");
	assert_eq!(read(workdir.join("closed.log")), format!("{session}\n"));
	assert_eq!(rig.sent().len(), 2, "a trigger was answered more than once");
}

/// A session holds the instructions it opened with, so a turn after the
/// operator changed them closes the waiting process and resumes the session
/// in a new one.
#[test]
fn new_instructions_start_the_waiting_agent_again() {
	let rig = Rig::new("bot-acp-instructions");
	let file = rig.dir.with_file_name("instructions.md");
	std::fs::write(&file, "Answer briefly.").unwrap();
	let mut settings = acp();
	settings["instructions"] = json!([file]);
	let bot = rig.serve(settings, None);
	rig.direct(1, "c1", "reply:one");
	rig.wait_for_replies(1);
	rig.wait_for_cursor(1);
	let workdir = rig.workdir("c1");
	let session = session(&rig, "c1");
	rig.direct(2, "c1", "reply:two");
	rig.wait_for_cursor(2);
	assert_eq!(logged_lines(&workdir, "runs.log").len(), 1);
	std::fs::write(&file, "Answer in French.").unwrap();
	rig.direct(3, "c1", "reply:three");
	assert_eq!(rig.wait_for_replies(3)[2]["text"], "three");
	rig.wait_for_cursor(3);
	assert_eq!(read(workdir.join("closed.log")), format!("{session}\n"));
	assert_eq!(logged_lines(&workdir, "runs.log").len(), 2);
	assert_eq!(read(workdir.join("opened.txt")), format!("resume {session}"));
	assert!(bot.stop().success(), "the bot exited with a failure");
}

#[test]
fn stop_cancels_an_acp_turn_and_the_next_turn_takes_its_process() {
	let rig = hosting("bot-acp-stop");
	let bot = rig.serve(acp(), None);
	rig.direct(1, "c1", "wait-file:never");
	let workdir = rig.workdir("c1");
	eventually("the agent to wait", || {
		workdir.join("waiting.marker").exists().then_some(())
	});
	std::fs::write(rig.rooms.join("control-calls"), "1 1 stop\n").unwrap();
	rig.wait_for_cursor(1);
	assert_eq!(logged_lines(&workdir, "cancelled.log").len(), 1);
	rig.direct(2, "c1", "reply:after");
	rig.wait_for_cursor(2);
	assert_eq!(lines(&rig), ["", "after"], "the stopped turn said nothing");
	assert_eq!(
		logged_lines(&workdir, "runs.log").len(),
		1,
		"the stop ended the process"
	);
	assert!(bot.stop().success(), "the bot exited with a failure");
}

#[test]
fn past_the_bound_the_thread_waiting_longest_closes_and_its_next_turn_resumes() {
	let rig = Rig::new("bot-acp-bound");
	let bot = rig.serve(acp(), None);
	// The bot's bound on the threads waiting between turns.
	let bound = 4;
	for n in 0..=bound {
		rig.direct(n + 1, &format!("c{n}"), "reply:hi");
		rig.wait_for_replies(usize::try_from(n + 1).unwrap());
		rig.wait_for_cursor(n + 1);
	}
	let workdir = rig.workdir("c0");
	let session = session(&rig, "c0");
	eventually("the oldest thread to close", || {
		(!read(workdir.join("closed.log")).is_empty()).then_some(())
	});
	assert_eq!(read(workdir.join("closed.log")), format!("{session}\n"));
	assert_eq!(read(rig.workdir("c1").join("closed.log")), "");
	rig.direct(bound + 2, "c0", "reply:back");
	rig.wait_for_cursor(bound + 2);
	assert_eq!(logged_lines(&workdir, "runs.log").len(), 2);
	assert_eq!(read(workdir.join("opened.txt")), format!("resume {session}"));
	assert!(bot.stop().success(), "the bot exited with a failure");
}

#[test]
fn a_refused_resume_starts_a_new_session_and_a_crash_or_a_sign_in_fails_the_turn() {
	let rig = Rig::new("bot-acp-fail");
	let bot = rig.serve(acp(), None);
	rig.direct(1, "c1", "reply:first");
	rig.wait_for_replies(1);
	rig.wait_for_cursor(1);
	let workdir = rig.workdir("c1");
	let session = session(&rig, "c1");

	// The crash ends the thread's process, and the turn's second try starts
	// another that resumes the session and crashes too.
	rig.direct(2, "c1", "crash");
	let sent = rig.wait_for_replies(2);
	assert_eq!(
		sent[1]["text"],
		format!(
			"{}: the agent stopped unexpectedly, after 2 tries.",
			words::COULD_NOT_ANSWER
		)
	);
	rig.wait_for_cursor(2);
	assert_eq!(logged_lines(&workdir, "runs.log").len(), 2);
	assert_eq!(read(workdir.join("opened.txt")), format!("resume {session}"));

	std::fs::write(workdir.join("refuse-resume"), "").unwrap();
	rig.direct(3, "c1", "reply:fresh");
	assert_eq!(rig.wait_for_replies(3)[2]["text"], "fresh");
	rig.wait_for_cursor(3);
	assert_eq!(read(workdir.join("opened.txt")), "new");
	let runs = logged_lines(&workdir, "runs.log");
	assert_eq!(runs.len(), 4, "the refused resume was tried once more fresh: {runs:?}");

	// Version 1 refuses the prompt's request, and version 2, which answered
	// the request when it took the prompt, refuses it before taking it.
	// The agent's own words reach no one.
	rig.direct(4, "c1", "fail:auth token sk-secret expired");
	let refusal = rig.wait_for_replies(4)[3]["text"].as_str().unwrap().to_owned();
	assert!(
		refusal.contains("sign-in") && !refusal.contains("sk-secret"),
		"{refusal}"
	);
	rig.wait_for_cursor(4);

	// An adapter that cannot start its agent says nothing about the stored
	// session. The crash ends the live process, the second try's resume is
	// refused, and the next turn resumes the same session again.
	let kept = self::session(&rig, "c1");
	let tried = logged_lines(&workdir, "runs.log").len();
	std::fs::write(workdir.join("refuse-resume"), "-32603").unwrap();
	rig.direct(5, "c1", "crash");
	let sent = rig.wait_for_replies(5);
	assert_eq!(
		sent[4]["text"],
		format!(
			"{}: the agent stopped unexpectedly, after 2 tries.",
			words::COULD_NOT_ANSWER
		)
	);
	rig.wait_for_cursor(5);
	assert_eq!(logged_lines(&workdir, "runs.log").len(), tried + 1);
	std::fs::remove_file(workdir.join("refuse-resume")).unwrap();
	rig.direct(6, "c1", "reply:back");
	assert_eq!(rig.wait_for_replies(6)[5]["text"], "back");
	rig.wait_for_cursor(6);
	assert_eq!(read(workdir.join("opened.txt")), format!("resume {kept}"));
	assert!(bot.stop().success(), "the bot exited with a failure");
	assert_eq!(rig.sent().len(), 6, "a trigger was answered more than once");
}

/// An adapter that answers a resume with a session other than the saved
/// one has lost the conversation's history: the member is told so, the
/// saved session is forgotten, and the next message starts a new session
/// and is answered.
#[test]
fn a_resume_answered_with_another_session_forgets_the_conversations_session() {
	let rig = Rig::new("bot-acp-mismatch");
	let bot = rig.serve(acp(), None);
	rig.direct(1, "c1", "reply:first");
	rig.wait_for_replies(1);
	rig.wait_for_cursor(1);
	assert!(bot.stop().success(), "the bot exited with a failure");
	let workdir = rig.workdir("c1");
	let session = session(&rig, "c1");

	std::fs::write(workdir.join("mismatch-resume"), "").unwrap();
	let bot = rig.serve(acp(), None);
	rig.direct(2, "c1", "reply:lost");
	assert_eq!(
		rig.wait_for_replies(2)[1]["text"],
		format!(
			"{}: the agent lost this conversation's history, so the next message starts a new one.",
			words::COULD_NOT_ANSWER
		)
	);
	rig.wait_for_cursor(2);
	let sessions: Value = serde_json::from_slice(&std::fs::read(rig.dir.join("sessions.json")).unwrap()).unwrap();
	assert!(
		sessions[HARNESS].get("c1").is_none(),
		"the saved session is forgotten: {sessions}"
	);

	rig.direct(3, "c1", "reply:fresh");
	assert_eq!(rig.wait_for_replies(3)[2]["text"], "fresh");
	rig.wait_for_cursor(3);
	let opens = logged_lines(&workdir, "opens.log");
	assert_eq!(opens[..2], [format!("new {session}"), format!("resume {session}")]);
	assert!(opens.len() == 3 && opens[2].starts_with("new "), "{opens:?}");
	assert_ne!(self::session(&rig, "c1"), session);
	assert_eq!(
		logged_lines(&workdir, "prompts.log").len(),
		2,
		"the lost turn reached no agent"
	);
	assert!(bot.stop().success(), "the bot exited with a failure");
}

#[test]
fn words_said_while_an_acp_agent_works_are_steered_into_its_turn() {
	let rig = Rig::new("bot-acp-steer");
	let bot = rig.serve(acp(), None);
	rig.direct(1, "c1", "wait-file:both seen");
	let workdir = rig.workdir("c1");
	eventually("the first turn to start", || {
		workdir.join("waiting.marker").exists().then_some(())
	});
	rig.direct(2, "c1", "and another thing");
	let steered = eventually("the line to be steered into the turn", || {
		std::fs::read_to_string(workdir.join("steered.txt")).ok()
	});
	assert!(steered.contains("and another thing"), "{steered}");
	std::fs::write(workdir.join("release"), "").unwrap();
	assert_eq!(rig.wait_for_replies(1)[0]["text"], "both seen");
	rig.wait_for_cursor(2);
	assert!(bot.stop().success(), "the bot exited with a failure");
	assert_eq!(rig.sent().len(), 1, "a steered line got a reply of its own");
	let runs = logged_lines(&workdir, "runs.log");
	assert_eq!(runs.len(), 1, "{runs:?}");
}

/// The scripted agent's `tour:` turn, which development deployments show, records
/// a step of every kind it plays, in the order it played them, and the
/// failed run as failed. Its subagent is handed its task by a call, as Pi
/// hands one, and shows as a step of its own whose card ends done.
#[test]
fn the_tour_turn_records_a_step_of_every_kind() {
	let rig = hosting("bot-acp-tour");
	let bot = rig.serve(acp(), None);
	rig.direct(1, "c1", "tour:Done.");
	let answer = eventually("the answer", || {
		lines(&rig).into_iter().find(|line| line.ends_with("Done."))
	});
	assert!(answer.starts_with("The reconnect test failed"), "{answer}");
	rig.wait_for_cursor(1);
	let object = eventually("the transcript", || transcripts(&rig).first().copied());
	let entries = hosted(&rig, object)["entries"].as_array().unwrap().clone();
	let labels: Vec<&str> = entries.iter().filter_map(|entry| entry["label"].as_str()).collect();
	let kinds = ["thought", "plan", "search", "read", "said", "subagent", "edit", "run"];
	for kind in kinds {
		assert!(labels.contains(&kind), "no {kind} step in {labels:?}");
	}
	let first = |kind: &str| labels.iter().position(|label| *label == kind);
	assert!(
		first("search") < first("read") && first("read") < first("edit"),
		"{labels:?}"
	);
	let runs: Vec<&Value> = entries.iter().filter(|entry| entry["label"] == "run").collect();
	let statuses: Vec<&Value> = runs.iter().map(|entry| &entry["status"]).collect();
	assert_eq!(statuses, [&json!("failed"), &json!("done")]);
	let card = calls(&rig)
		.iter()
		.find(|call| call["call"] == "open-under")
		.and_then(|call| call["base"].as_u64())
		.expect("no subagent card opened");
	assert_eq!(progress(&hosted(&rig, card)), closed("done"));
	assert!(bot.stop().success(), "the bot exited with a failure");
}

/// The scripted agent on `rig`'s `PATH` as Claude Code's published
/// adapter, in the directory this returns.
fn published(rig: &mut Rig, label: &str) -> Scratch {
	let published = Scratch::create(label);
	std::os::unix::fs::symlink(
		env!("CARGO_BIN_EXE_rooms-bot-scripted-agent"),
		published.join("claude-agent-acp"),
	)
	.unwrap();
	let current = std::env::var_os("PATH").unwrap_or_default();
	let paths = std::iter::once(published.to_path_buf()).chain(std::env::split_paths(&current));
	rig.path = Some(std::env::join_paths(paths).unwrap());
	published
}

/// Claude Code's published adapter runs through the bot's own adapter, so a
/// bot in bot session scope shares one session with it. The scripted agent
/// answers under the published program's name and opens in the mode the
/// plug asks for.
#[test]
fn a_published_adapter_answers_a_shared_turn_through_the_bot_adapter() {
	let mut rig = hosting("bot-acp-published");
	let _published = published(&mut rig, "bot-acp-published-program");
	let flags = json!({"harness": ["claude"], "permission": ["full"], "extensions": ["installed"],
		"session-scope": ["bot"]});
	let bot = rig.serve(flags, None);
	rig.room(1, "r1", "reply:room one", true);
	rig.wait_for_cursor(1);
	assert_eq!(lines(&rig), ["room one"]);
	let runs = logged_lines(&rig.dir.join("agent-workspace"), "runs.log");
	assert_eq!(runs.len(), 1, "the scripted agent ran as the published program");
	assert!(bot.stop().success());
}

/// The parent of process `pid`, as `/proc` reports it.
pub(super) fn parent(pid: i32) -> i32 {
	let stat = std::fs::read_to_string(format!("/proc/{pid}/stat")).unwrap();
	let (_, after) = stat.rsplit_once(')').unwrap();
	after.split_whitespace().nth(1).unwrap().parse().unwrap()
}

/// A published adapter that ends between two messages of a conversation
/// ends the bot's adapter with it, so the next message starts a new one that
/// resumes the stored session on the turn's first try.
#[test]
fn a_harness_that_ends_between_messages_is_resumed_on_the_stored_session() {
	use nix::{
		sys::signal::{Signal, kill},
		unistd::Pid,
	};
	let mut rig = Rig::new("bot-acp-published-ends");
	let _published = published(&mut rig, "bot-acp-published-ends-program");
	let bot = rig.serve(
		json!({"harness": ["claude"], "permission": ["full"], "extensions": ["installed"]}),
		None,
	);
	rig.direct(1, "c1", "reply:first");
	assert_eq!(rig.wait_for_replies(1)[0]["text"], "first");
	rig.wait_for_cursor(1);
	let workdir = rig.workdir("c1");
	assert_eq!(read(workdir.join("opened.txt")), "new");
	let sessions: Value = serde_json::from_slice(&std::fs::read(rig.dir.join("sessions.json")).unwrap()).unwrap();
	let stored = sessions["claude"]["c1"].as_str().unwrap().to_owned();
	let harness = recorded_pid(&workdir, "harness.pid");
	let adapter = parent(harness);
	kill(Pid::from_raw(harness), Signal::SIGKILL).unwrap();
	assert!(gone(adapter), "the bot's adapter outlived its harness");

	rig.direct(2, "c1", "reply:second");
	assert_eq!(rig.wait_for_replies(2)[1]["text"], "second");
	rig.wait_for_cursor(2);
	assert_eq!(read(workdir.join("opened.txt")), format!("resume {stored}"));
	let log = rig.log();
	assert!(
		!log.contains("stopped unexpectedly"),
		"a try failed on the ended agent: {log}"
	);
	assert!(bot.stop().success(), "the bot exited with a failure");
	assert_eq!(rig.sent().len(), 2, "a trigger was answered more than once");
}
