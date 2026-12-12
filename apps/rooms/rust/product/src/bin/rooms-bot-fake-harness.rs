//! A scripted stand-in for a coding harness, used only by the Rooms bot's
//! process tests. It reads the prompt on stdin and obeys the last directive in
//! the text of its JSON lines, so a test places a failure at an exact point of
//! a turn.
//!
//! Directives: `reply:<text>`, `exit-after-reply:<text>`, `crash`,
//! `crash-once`, `hang`, `slow-once:<text>`, `wait-file:<text>` (answers once
//! a `release` file exists in the working directory), `outage-then-wait:<text>`
//! (the first run reports an `outage` failure and exits 1, and later runs wait
//! as `wait-file:` does), and `long:<bytes>` (an
//! answer of that many bytes in numbered paragraphs), `describe-files`
//! (answers with the saved path, size and SHA-256 of each file the last
//! message carried), and `act:<json array>` (runs the sibling
//! `rooms-bot control <request>` once for each request in the array, saves
//! each stdout as `act-<n>.out` and each stderr as `act-<n>.err` in the
//! working directory, and answers with the exit codes, or with the silent
//! final answer for `act-quietly:<json array>`; a request `{"after": "<file>"}` runs no verb and waits
//! until that file exists in the working directory, so a test can read what an
//! earlier action printed before a later one runs), `act-once:<json array>` (the same, as an agent that
//! follows its prompt: it skips a request whose verb the prompt's bot record
//! says not to repeat, a line `- <verb> ...` holding "Do not", and answers
//! `skipped` for it, after a `go` file exists in the working directory, so a
//! test can place the files it sends first), `fail:<kind> <message>` (reports a failure of that kind,
//! `auth`, `rate`, `refused`, `outage`, or `crash`, with the message and exits 1),
//! `reject-resume:<text>` (a resumed run reports a failure without naming a
//! session and exits 1, as an agent does with a session it cannot find, and
//! a new run answers with the text), `reject-resume-crash` (the same, and
//! a new run crashes), `reject-resume-slow:<seconds>` (a resumed run waits
//! that long, then fails as `reject-resume:` does, and a new run writes
//! `fresh.marker` and never answers), `remember:<file> <summary>` (writes the
//! summary as the first line of `memory/<file>` under
//! `GLOWCAP_ROOMS_TURN_HOME` and answers with the path it wrote), and
//! `recall` (answers with the memories the prompt lists, as
//! `<file>=<summary>` separated by ` | `, then `unlisted=<count>`),
//! `steps:<text>` (takes a tool step and says a draft, then answers), and
//! `steps-then-wait:<text>` (the same, then waits as `wait-file:` does, takes one
//! more tool step, and answers), and `subagent:<text>` (hands a task to a
//! subagent that takes a tool step and ends with an answer, then answers).
//! The `directives` module reads each directive from the prompt.
//!
//! A `hang`, an unreleased `wait-file`, a first `slow-once`, or a new
//! `reject-resume-slow:` run would idle forever, so the harness ends itself,
//! and the `sleep` a `hang` started, after [`SELF_DEADLINE`].
//!
//! State lives in the working directory: `harness.pid`, `prompt.txt`,
//! `settings.txt`, `environment.txt` (the environment the bot gave it, one
//! `NAME=value` per line), `child.pid`, the `*.marker` files, and `runs.log`,
//! which gains one line each time the harness starts.
#[path = "rooms-bot-fake/directives.rs"]
mod directives;

use directives::{
	act, describe_files, directive, fail, long_answer, recall, record_environment, remember, second_choice, wait_for,
};
use std::{
	io::{Read, Write},
	process::{Command, Stdio},
	sync::atomic::{AtomicU32, Ordering},
	time::Duration,
};

/// How long the harness lives at most, so a test that fails never leaves one
/// running.
const SELF_DEADLINE: Duration = Duration::from_secs(120);

/// The process number of the `sleep` a `hang` started, or 0.
static CHILD: AtomicU32 = AtomicU32::new(0);

/// Exit after [`SELF_DEADLINE`], ending the child it spawned first.
fn start_deadline() {
	std::thread::spawn(|| {
		std::thread::sleep(SELF_DEADLINE);
		let child = CHILD.load(Ordering::SeqCst);
		if let Some(pid) = i32::try_from(child).ok().filter(|pid| *pid > 1) {
			// best-effort: a child that already ended needs no signal.
			let _ = nix::sys::signal::kill(nix::unistd::Pid::from_raw(pid), nix::sys::signal::Signal::SIGKILL);
		}
		eprintln!("fake harness: self-deadline reached");
		std::process::exit(2);
	});
}

fn record_run(resumed: Option<&str>) {
	let line = format!("run pid={} resume={}\n", std::process::id(), resumed.unwrap_or("-"));
	let written = std::fs::OpenOptions::new()
		.create(true)
		.append(true)
		.open("runs.log")
		.and_then(|mut file| file.write_all(line.as_bytes()));
	if let Err(error) = written {
		fail("cannot record its run", error);
	}
}

fn emit(line: &str) {
	let mut out = std::io::stdout().lock();
	// best-effort: a bot that stopped reading has already decided this turn.
	let _ = writeln!(out, "{line}").and_then(|()| out.flush());
}

fn json_line(key: &str, value: &str) -> String {
	serde_json::json!({ key: value }).to_string()
}

fn idle() -> ! {
	loop {
		std::thread::sleep(Duration::from_secs(60));
	}
}

fn main() {
	let mut args = std::env::args().skip(1);
	let mut resumed = None;
	let mut settings = Vec::new();
	while let Some(arg) = args.next() {
		match arg.as_str() {
			"--resume" | "--system" | "--model" | "--permission" => {
				let value = args.next().unwrap_or_default();
				if arg == "--resume" {
					resumed = Some(value.clone());
				}
				settings.push(format!("{arg} {}", value.replace('\n', "\\n")));
			}
			_ => {}
		}
	}
	start_deadline();
	record_run(resumed.as_deref());
	if let Err(error) = std::fs::write("harness.pid", std::process::id().to_string()) {
		fail("cannot record its pid", error);
	}
	let mut prompt = String::new();
	if let Err(error) = std::io::stdin().read_to_string(&mut prompt) {
		fail("cannot read the prompt", error);
	}
	if let Err(error) = std::fs::write("settings.txt", settings.join("\n")) {
		fail("cannot record its settings", error);
	}
	if let Err(error) = std::fs::write("prompt.txt", &prompt) {
		fail("cannot record its prompt", error);
	}
	record_environment();
	let directed = directive(&prompt);
	if let (Some(session), Some(("missing-resume:", _))) = (&resumed, &directed) {
		emit(&json_line("missing", session));
		std::process::exit(1);
	}
	if let (Some(_), Some((key @ ("reject-resume:" | "reject-resume-crash" | "reject-resume-slow:"), text))) =
		(&resumed, &directed)
	{
		if *key == "reject-resume-slow:" {
			let wait: u64 = text
				.trim()
				.parse()
				.unwrap_or_else(|error| fail("reject-resume-slow: needs whole seconds", error));
			// A wait past the self-deadline would end the harness first.
			if wait >= SELF_DEADLINE.as_secs() {
				fail("reject-resume-slow: outlasts the self-deadline", wait);
			}
			std::thread::sleep(Duration::from_secs(wait));
		}
		emit(&serde_json::json!({"failure": "crash", "message": "no conversation found"}).to_string());
		eprintln!("fake harness: {key} refused the session");
		std::process::exit(1);
	}
	// A new session has the UUID form every harness session id has.
	let session = resumed.unwrap_or_else(|| format!("fa4e0000-0000-4000-8000-{:012x}", std::process::id()));
	emit(&json_line("session", &session));
	emit(&json_line("activity", "thinking"));
	emit(&json_line("text", "working"));
	// A private follow-up proof asks for the second of two choices from the
	// bot's own prior speech.
	if let Some(answer) = second_choice(&prompt) {
		emit(&json_line("final", &answer));
		return;
	}
	let marker = |name: &str| std::path::Path::new(name).exists();
	let mark = |name: &str| {
		if let Err(error) = std::fs::write(name, "") {
			fail("cannot write a marker", error);
		}
	};
	let Some((key, text)) = directed else {
		emit(&json_line("final", "no directive"));
		return;
	};
	match key {
		"exit-after-reply:" => {
			emit(&json_line("final", &text));
			std::process::exit(1);
		}
		"reply:" | "reject-resume:" | "missing-resume:" => emit(&json_line("final", &text)),
		"fail:" => {
			let (kind, message) = text.split_once(' ').unwrap_or((text.as_str(), ""));
			emit(&serde_json::json!({"failure": kind, "message": message}).to_string());
			std::process::exit(1);
		}
		"crash-once" if marker("crash.marker") => emit(&json_line("final", "recovered")),
		"crash-once" | "crash" | "reject-resume-crash" => {
			if key == "crash-once" {
				mark("crash.marker");
			}
			eprintln!("fake harness: crash");
			std::process::exit(3);
		}
		"hang" => {
			match Command::new("sleep").arg("300").stdin(Stdio::null()).spawn() {
				Ok(child) => {
					CHILD.store(child.id(), Ordering::SeqCst);
					if let Err(error) = std::fs::write("child.pid", child.id().to_string()) {
						fail("cannot record its child", error);
					}
				}
				Err(error) => fail("cannot start sleep", error),
			}
			idle();
		}
		"reject-resume-slow:" => {
			mark("fresh.marker");
			idle();
		}
		"slow-once:" if marker("slow.marker") => emit(&json_line("final", &text)),
		"slow-once:" => {
			mark("slow.marker");
			idle();
		}
		"outage-then-wait:" if !marker("outage.marker") => {
			mark("outage.marker");
			emit(&serde_json::json!({"failure": "outage", "message": "unavailable"}).to_string());
			std::process::exit(1);
		}
		"steps:" | "steps-then-wait:" => {
			emit(&json_line("activity", "looking around"));
			emit(&json_line("text", "a draft"));
			if key == "steps-then-wait:" {
				mark("waiting.marker");
				wait_for("release");
				emit(&json_line("activity", "looking again"));
			}
			emit(&json_line("final", &text));
		}
		"subagent:" => {
			emit(&serde_json::json!({"handed": "find the loop", "key": "s", "agent": "scout"}).to_string());
			emit(&serde_json::json!({"activity": "peeking", "within": "s"}).to_string());
			emit(&serde_json::json!({"ended": "s", "result": "it is in retry.rs"}).to_string());
			emit(&json_line("final", &text));
		}
		"wait-file:" | "outage-then-wait:" => {
			mark("waiting.marker");
			wait_for("release");
			emit(&json_line("final", &text));
		}
		"long:" => match text.trim().parse() {
			Ok(bytes) => emit(&json_line("final", &long_answer(bytes))),
			Err(error) => fail("long: needs a byte count", error),
		},
		"describe-files" => emit(&json_line("final", &describe_files(&prompt))),
		"act:" => emit(&json_line("final", &act(&text, None))),
		"act-quietly:" => {
			act(&text, None);
			emit(&json_line("final", "[[no reply]]"));
		}
		"act-once:" => {
			wait_for("go");
			emit(&json_line("final", &act(&text, Some(&prompt))));
		}
		"remember:" => emit(&json_line("final", &remember(text.trim()))),
		"recall" => emit(&json_line("final", &recall(&prompt))),
		_ => emit(&json_line("final", "no directive")),
	}
}
