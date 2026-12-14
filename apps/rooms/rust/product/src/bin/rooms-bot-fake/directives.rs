//! The directives both stand-ins for a coding agent obey, used only by the
//! Rooms bot's process tests: `rooms-bot-fake-harness` and the ACP agent
//! `rooms-bot-fake-acp`. A test writes a directive in a line, and the
//! stand-in reads it from the prompt the bot gives it, so a test places an
//! answer, a step, an action, or a failure at an exact point of a turn.
//! Each stand-in says what its directives do in its own header.
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::{path::Path, process::Command, time::Duration};

/// Every directive key. A text that holds several obeys the first key in the
/// text, and of two keys at one place the one listed first, so a key that is
/// a prefix of another comes after it.
const KEYS: &[&str] = &[
	"missing-resume:",
	"reject-resume-crash",
	"reject-resume-slow:",
	"reject-resume:",
	"fail:",
	"exit-after-reply:",
	"reply:",
	"crash-once",
	"crash",
	"hang",
	"slow-once:",
	"wait-file:",
	"steps-then-wait:",
	"steps:",
	"subagent:",
	"outage-then-wait:",
	"long:",
	"describe-files",
	"act-once:",
	"act-quietly:",
	"act:",
	"remember:",
	"recall",
	"ask-run:",
	"ask-read:",
	"ask-color:",
	"ask-name:",
	"ask-form:",
	"tour:",
];

/// The directive the newest message of `prompt` holds, as its key and the
/// text after it. A prompt of message lines is read from its last line that
/// has a `text` or `task`. A prompt that has none is read from its own last
/// line that holds a key.
pub fn directive(prompt: &str) -> Option<(&'static str, String)> {
	let texts: Vec<String> = prompt
		.lines()
		.filter_map(|line| {
			let message = serde_json::from_str::<Value>(line).ok()?;
			Some(
				message
					.get("task")
					.or_else(|| message.get("text"))?
					.as_str()?
					.to_owned(),
			)
		})
		.collect();
	let lines: Vec<String> = if texts.is_empty() {
		prompt.lines().map(str::to_owned).collect()
	} else {
		texts
	};
	lines.iter().rev().find_map(|text| {
		// An act request can contain another directive as a scheduled task.
		// The outer command is the one obeyed.
		let (start, key) = KEYS
			.iter()
			.filter_map(|&key| text.find(key).map(|at| (at, key)))
			.min_by_key(|(at, _)| *at)?;
		Some((key, text.get(start + key.len()..)?.to_owned()))
	})
}

/// Numbered paragraphs of about a thousand bytes, `bytes` long in all.
pub fn long_answer(bytes: usize) -> String {
	let mut text = String::new();
	let mut paragraph = 0;
	while text.len() < bytes {
		if !text.is_empty() {
			text.push_str("\n\n");
		}
		let head = format!("p{paragraph} ");
		let body = 1000usize
			.min(bytes.saturating_sub(text.len()))
			.saturating_sub(head.len());
		text.push_str(&head);
		text.push_str(&"x".repeat(body));
		paragraph += 1;
	}
	text
}

/// The files the last prompt line that has any carries, one answer part each.
pub fn describe_files(prompt: &str) -> String {
	let files = prompt
		.lines()
		.rev()
		.filter_map(|line| serde_json::from_str::<Value>(line).ok())
		.find_map(|line| line.get("files").and_then(Value::as_array).cloned())
		.unwrap_or_default();
	let parts: Vec<String> = files
		.iter()
		.map(|file| match file.get("saved").and_then(Value::as_str) {
			Some(saved) => match std::fs::read(saved) {
				Ok(bytes) => {
					let hash: String = Sha256::digest(&bytes)
						.iter()
						.map(|byte| format!("{byte:02x}"))
						.collect();
					format!("{saved} bytes={} sha256={hash}", bytes.len())
				}
				Err(error) => format!("{saved} unreadable: {error}"),
			},
			None => format!(
				"skipped: {}",
				file.get("skipped").and_then(Value::as_str).unwrap_or("?")
			),
		})
		.collect();
	if parts.is_empty() {
		"no files".into()
	} else {
		parts.join(" | ")
	}
}

/// Whether the prompt's record of the bot says not to repeat `verb`: a line
/// that starts `- <verb> ` and holds "Do not".
fn told_not_to(prompt: &str, verb: &str) -> bool {
	let start = format!("- {verb} ");
	prompt
		.lines()
		.any(|line| line.starts_with(&start) && line.contains("Do not"))
}

/// Wait until the file `name` exists in the working directory.
pub fn wait_for(name: &str) {
	while !Path::new(name).exists() {
		std::thread::sleep(Duration::from_millis(20));
	}
}

/// Run each request in `array` as `rooms-bot control <request>` and describe
/// what it printed. With a `prompt`, a request it says not to repeat is
/// skipped, as an agent that follows the prompt skips it.
pub fn act(array: &str, prompt: Option<&str>) -> String {
	let requests: Vec<Value> = match serde_json::from_str(array) {
		Ok(requests) => requests,
		Err(error) => fail("act: needs a JSON array of requests", error),
	};
	let bot = match std::env::current_exe() {
		Ok(path) => path.with_file_name("rooms-bot"),
		Err(error) => fail("cannot find rooms-bot", error),
	};
	requests
		.iter()
		.enumerate()
		.map(|(at, request)| {
			if let Some(file) = request.get("after").and_then(Value::as_str) {
				wait_for(file);
				return "after".to_owned();
			}
			let verb = request.get("verb").and_then(Value::as_str).unwrap_or_default();
			if prompt.is_some_and(|prompt| told_not_to(prompt, verb)) {
				return "skipped".to_owned();
			}
			match Command::new(&bot).arg("control").arg(request.to_string()).output() {
				Ok(output) => {
					// Tests read each stream as soon as its path appears.
					for (stream, bytes) in [("out", &output.stdout), ("err", &output.stderr)] {
						let name = format!("act-{at}.{stream}");
						if let Err(error) =
							rooms_platform::storage::atomic::replace_at(Path::new("."), &name, [bytes.as_slice()])
						{
							fail("cannot save an action's output", format_args!("{error:?}"));
						}
					}
					format!("exit={}", output.status.code().unwrap_or(-1))
				}
				Err(error) => format!("could not run rooms-bot: {error}"),
			}
		})
		.collect::<Vec<_>>()
		.join(" ")
}

/// Write one memory in the home the turn's variable names.
pub fn remember(text: &str) -> String {
	let Some((file, summary)) = text.split_once(' ') else {
		fail("remember: needs a file and a summary", text);
	};
	let home = match std::env::var("GLOWCAP_ROOMS_TURN_HOME") {
		Ok(home) => std::path::PathBuf::from(home),
		Err(error) => fail("remember: GLOWCAP_ROOMS_TURN_HOME", error),
	};
	let path = home.join("memory").join(file);
	if let Err(error) = std::fs::write(&path, format!("{summary}\nwritten by a turn\n")) {
		fail("remember: cannot write the memory", error);
	}
	path.display().to_string()
}

/// The memories the prompt lists, and how many it says are not listed.
pub fn recall(prompt: &str) -> String {
	let mut parts: Vec<String> = prompt
		.lines()
		.filter_map(|line| serde_json::from_str::<Value>(line).ok())
		.filter_map(|line| {
			let file = line.get("file")?.as_str()?.to_owned();
			Some(match line.get("summary").and_then(Value::as_str) {
				Some(summary) => format!("{file}={summary}"),
				None => file,
			})
		})
		.collect();
	let unlisted = prompt
		.lines()
		.find_map(|line| line.strip_suffix(" older memories are not listed. List your memory directory to see them."))
		.unwrap_or("0");
	parts.push(format!("unlisted={unlisted}"));
	parts.join(" | ")
}

/// The answer to a private follow-up that asks for the second of two choices
/// from the bot's own prior speech, derived from the prompt, or None when
/// the newest message asks for none.
pub fn second_choice(prompt: &str) -> Option<String> {
	let rows: Vec<Value> = prompt
		.lines()
		.filter_map(|line| serde_json::from_str::<Value>(line).ok())
		.collect();
	if !matches!(rows.last()?["text"].as_str(), Some("the second" | "the second again")) {
		return None;
	}
	let answer = rows
		.iter()
		.find(|row| row["speaker"] == "you")
		.and_then(|row| row["text"].as_str())
		.and_then(|question| question.strip_suffix('?'))
		.and_then(|question| question.rsplit_once(" or "))
		.map_or("no prior private choice", |(_, second)| second);
	Some(answer.to_owned())
}

/// Record the environment the bot gave the stand-in, one `NAME=value` per
/// line, in `environment.txt`.
pub fn record_environment() {
	let environment: Vec<String> = std::env::vars_os()
		.map(|(name, value)| format!("{}={}", name.to_string_lossy(), value.to_string_lossy()))
		.collect();
	if let Err(error) = std::fs::write("environment.txt", environment.join("\n")) {
		fail("cannot record its environment", error);
	}
}

/// Report what went wrong and exit 2, a status no directive uses.
pub fn fail(what: &str, error: impl std::fmt::Display) -> ! {
	eprintln!("stand-in agent: {what}: {error}");
	std::process::exit(2);
}
