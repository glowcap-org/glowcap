//! The scripted agent of the Rooms bot's tests, which the `scripted` plug of
//! the bot's own adapter runs as a published adapter is run. It speaks ACP
//! version 2, opens or resumes a session as the `session` module says, and
//! obeys the directive in each prompt's newest message, as the `directives`
//! module says. A prompt with no directive is answered with `no directive`.
//!
//! It offers a system prompt, appended or in place of its own, the Rooms
//! server over stdio, and prompt delivery's `steer`. It echoes each prompt
//! as a `user_message`, refuses any other delivery as invalid params, and
//! answers a steer only after the work it joined ends. An asked request
//! waits for the bot's answer, and every answer is appended to `answers.log`.
//! `session/cancel` ends a waiting prompt as cancelled and appends a line to
//! `cancelled.log`, and `session/close` appends the session to `closed.log`.
//! A `hold-close` file leaves `session/close` unanswered, so the bot closes
//! the process by its grace.
//!
//! The agent ends at the end of its input, unless an `outlive-input` file
//! exists then, as an agent that runs on after its client is gone. It ends
//! itself, and the `sleep` a `hang` started, after [`SELF_DEADLINE`].
//!
//! State lives in the working directory: `runs.log` gains a line per start,
//! `harness.pid` and `environment.txt` record the process, `prompt.txt`
//! holds the last prompt's text, `prompts.log` gains a line per prompt, and
//! `continued.txt` says whether that prompt continued a session an earlier
//! prompt or run had.
#[path = "rooms-bot-scripted/asking.rs"]
mod asking;
#[path = "rooms-bot-scripted/directives.rs"]
mod directives;
#[path = "rooms-bot-scripted/session.rs"]
mod session;
#[path = "rooms-bot-scripted/tour.rs"]
mod tour;

use directives::{
	act, describe_files, directive, long_answer, recall, record_environment, remember, second_choice, wait_for,
};
use serde_json::{Value, json};
use std::{
	collections::VecDeque,
	io::{BufRead, Write},
	path::Path,
	process::{Command, Stdio},
	sync::{
		atomic::{AtomicU32, Ordering},
		mpsc,
	},
	time::{Duration, Instant},
};

/// How long the agent lives at most, so a test that fails never leaves one
/// running, even while a directive blocks the agent's work.
const SELF_DEADLINE: Duration = Duration::from_secs(120);

/// The process number of the `sleep` a `hang` started, or 0.
static CHILD: AtomicU32 = AtomicU32::new(0);

fn main() {
	std::thread::spawn(|| {
		std::thread::sleep(SELF_DEADLINE);
		if let Some(pid) = i32::try_from(CHILD.load(Ordering::SeqCst)).ok().filter(|pid| *pid > 1) {
			// best-effort: a child that already ended needs no signal.
			let _ = nix::sys::signal::kill(nix::unistd::Pid::from_raw(pid), nix::sys::signal::Signal::SIGKILL);
		}
		directives::fail("self-deadline", "reached");
	});
	let dir = std::env::current_dir().unwrap_or_default();
	append(&dir.join("runs.log"), "run");
	write(&dir.join("harness.pid"), &std::process::id().to_string());
	record_environment();
	let run = std::fs::read_to_string(dir.join("runs.log"))
		.unwrap_or_default()
		.lines()
		.count();
	let (lines, input) = mpsc::channel();
	std::thread::spawn(move || {
		for line in std::io::stdin().lock().lines().map_while(Result::ok) {
			if lines.send(line).is_err() {
				return;
			}
		}
	});
	let mut agent = Agent {
		dir,
		run,
		session: String::new(),
		messages: 0,
		origin: None,
		waiting: None,
		late: Vec::new(),
		asking: false,
		model: "small".into(),
		mode: None,
		prompts: 0,
	};
	loop {
		match input.recv_timeout(Duration::from_millis(20)) {
			Ok(line) => agent.read(&line),
			Err(mpsc::RecvTimeoutError::Timeout) => agent.poll(),
			Err(mpsc::RecvTimeoutError::Disconnected) if agent.dir.join("outlive-input").exists() => loop {
				std::thread::sleep(Duration::from_secs(1));
			},
			Err(mpsc::RecvTimeoutError::Disconnected) => return,
		}
	}
}

/// What a parked prompt does once `release` exists.
enum Release {
	/// Answer with the text.
	Say(String),
	/// Run one more command step, then answer with the text.
	Step(String),
	/// Nothing: only a cancel ends it.
	Never,
	/// Nothing, and a cancel finds the answer already written: the text is
	/// said and the work ends as a finished turn.
	Crossing(String),
	/// Play the beats left, the next once the instant passes. It needs no
	/// `release`.
	Tour(VecDeque<tour::Beat>, Instant),
}

struct Agent {
	dir: std::path::PathBuf,
	/// Which start of the agent this is, from 1, which keeps the message ids
	/// of a resumed session apart from an earlier run's.
	run: usize,
	session: String,
	/// How many messages the agent has named, for their ids.
	messages: u64,
	/// The prompt that started the foreground work. Steers join that work.
	origin: Option<String>,
	/// What the work parked until `release` or a cancel does once released.
	waiting: Option<Release>,
	/// Steers taken, by request id and message id, which are answered after
	/// the work ends.
	late: Vec<(Value, String)>,
	/// Whether the work waits for the bot to answer a request.
	asking: bool,
	/// The value of the session's `model` setting.
	model: String,
	/// The `mode` the opening asked for, when it asked for one.
	mode: Option<String>,
	/// How many prompts the open session has taken.
	prompts: usize,
}

impl Agent {
	fn read(&mut self, line: &str) {
		let Ok(message) = serde_json::from_str::<Value>(line) else {
			return;
		};
		let (id, params) = (message["id"].clone(), &message["params"]);
		if message.get("method").is_none() {
			self.answered(&message);
			return;
		}
		match message["method"].as_str() {
			Some("initialize") => answer(
				&id,
				json!({"protocolVersion": 2, "info": {"name": "rooms-bot-scripted-agent", "version": "1"},
					"_meta": {"rooms.glowcap.dev:workOrigins": true},
					"capabilities": {"session": {"systemPrompt": {"mode": {"override": {}}}, "mcp": {"stdio": {}},
						"prompt": {"delivery": {"steer": {}}}}}}),
			),
			Some("session/new") => self.open(&id, params),
			Some("session/set_config_option") => self.set_option(&id, params),
			Some("session/resume") => self.resume(&id, params),
			Some("session/prompt") if !matches!(params["delivery"].as_str(), None | Some("steer")) => {
				send(
					&json!({"jsonrpc": "2.0", "id": id, "error": {"code": -32602, "message": "delivery not offered"}}),
				);
			}
			Some("session/prompt") if self.waiting.is_some() => {
				append(&self.dir.join("steered.txt"), &text(params).replace('\n', " "));
				let inserted = self.name("u");
				self.echo(&inserted, params);
				self.late.push((id, inserted));
			}
			Some("session/prompt") if signs_in(&text(params)) => {
				error_with(&id, -32000, &signed_out(&text(params)));
			}
			Some("session/prompt") => {
				let inserted = self.name("u");
				self.echo(&inserted, params);
				answer(&id, json!({"messageId": inserted}));
				self.state(json!({"state": "running"}));
				self.origin = Some(inserted.clone());
				self.prompt(&text(params), &inserted);
			}
			Some("session/cancel") => {
				append(&self.dir.join("cancelled.log"), &self.session);
				match self.waiting.take() {
					Some(Release::Crossing(text)) => self.answer(&text),
					Some(_) => self.stopped("cancelled"),
					None if std::mem::take(&mut self.asking) => self.stopped("cancelled"),
					None => {}
				}
			}
			Some("session/close") => {
				append(&self.dir.join("closed.log"), &self.session);
				if !self.dir.join("hold-close").exists() {
					answer(&id, json!({}));
				}
			}
			_ => {}
		}
	}

	/// Work on one prompt, whose request was answered when it was inserted.
	fn prompt(&mut self, prompt: &str, message_id: &str) {
		write(&self.dir.join("prompt.txt"), prompt);
		append(&self.dir.join("prompts.log"), "prompt");
		self.prompts += 1;
		write(
			&self.dir.join("continued.txt"),
			&(self.prompts > 1 || self.resumed()).to_string(),
		);
		if let Some(answer) = second_choice(prompt) {
			return self.answer(&answer);
		}
		let Some((key, text)) = directive(prompt) else {
			return self.answer("no directive");
		};
		let marker = |name: &str| self.dir.join(name).exists();
		match key {
			"reply:" => self.answer(&text),
			"exit-after-reply:" => {
				self.answer(&text);
				std::process::exit(1);
			}
			// `auth` refused the prompt's request before its work began.
			"fail:" => match text.split_once(' ').unwrap_or((text.as_str(), "")) {
				("refused", _) => self.stopped("refusal"),
				("rate", message) => self.failed("rate_limited", message),
				("outage", message) => self.failed("overloaded", message),
				_ => crash(),
			},
			"outage-then-wait:" if !marker("outage.marker") => {
				write(&self.dir.join("outage.marker"), "");
				self.failed("overloaded", "unavailable");
			}
			"crash-once" if marker("crash.marker") => self.answer("recovered"),
			"crash-once" => {
				write(&self.dir.join("crash.marker"), "");
				crash();
			}
			"crash" => crash(),
			"slow-once:" if marker("slow.marker") => self.answer(&text),
			"slow-once:" => {
				write(&self.dir.join("slow.marker"), "");
				self.waiting = Some(Release::Never);
			}
			"answer-at-cancel:" => self.waiting = Some(Release::Crossing(text)),
			"hang" => self.hang(),
			"wait-file:" | "outage-then-wait:" => {
				write(&self.dir.join("waiting.marker"), "");
				self.waiting = Some(Release::Say(text));
			}
			"steps:" | "steps-then-wait:" => {
				self.say("a draft");
				self.step("looking around");
				if key == "steps:" {
					return self.answer(&text);
				}
				write(&self.dir.join("waiting.marker"), "");
				self.waiting = Some(Release::Step(text));
			}
			"long:" => match text.trim().parse() {
				Ok(bytes) => self.answer(&long_answer(bytes)),
				Err(error) => directives::fail("long: needs a byte count", error),
			},
			"describe-files" => self.answer(&describe_files(prompt)),
			"act:" => self.answer(&act(&text, None)),
			"act-quietly:" => {
				act(&text, None);
				self.answer("[[no reply]]");
			}
			"act-once:" => {
				wait_for("go");
				self.answer(&act(&text, Some(prompt)));
			}
			"remember:" => self.answer(&remember(text.trim())),
			"recall" => self.answer(&recall(prompt)),
			"ask-run:" => self.ask_permission("execute", &format!("cat {text}"), &text, message_id),
			"ask-read:" => self.ask_permission("read", &format!("Read {text}"), &text, message_id),
			"ask-color:" => {
				let color = json!({"type": "string", "enum": ["red", "blue"]});
				self.ask_question("Which color?", json!({"answer": color}), message_id);
			}
			"ask-name:" => {
				let name = json!({"type": "string"});
				self.ask_question("Name the release", json!({"answer": name}), message_id);
			}
			"ask-form:" => {
				let fields = json!({"a_color": {"type": "string", "description": "Which color?", "enum": ["red", "blue"]},
					"b_name": {"type": "string", "description": "Name the release"}});
				self.ask_question("Describe the release", fields, message_id);
			}
			"tour:" => {
				let tag = self.name("t");
				self.waiting = Some(Release::Tour(tour::tour(&tag, &text).into(), Instant::now()));
			}
			"subagent:" => self.subagent(&text),
			key => directives::fail("the scripted agent does not obey", key),
		}
	}

	/// Say `text` and end the work.
	fn answer(&mut self, text: &str) {
		self.say(text);
		self.stopped("end_turn");
	}

	/// One command step titled `title`, begun and completed.
	fn step(&mut self, title: &str) {
		let id = self.name("t");
		self.work_update(
			json!({"sessionUpdate": "tool_call_update", "toolCallId": id, "title": title, "kind": "execute",
			"status": "in_progress"}),
		);
		self.update(
			json!({"sessionUpdate": "tool_call_update", "toolCallId": id, "status": "completed",
			"content": [{"type": "content", "content": {"type": "text", "text": "done"}}]}),
		);
	}

	fn poll(&mut self) {
		if let Some(Release::Tour(beats, due)) = &mut self.waiting {
			if Instant::now() < *due {
				return;
			}
			*due = Instant::now() + tour::BEAT;
			match beats.pop_front() {
				Some(tour::Beat::Update(update)) => self.work_update(update),
				Some(tour::Beat::Answer(text)) => {
					self.waiting = None;
					self.answer(&text);
				}
				None => self.waiting = None,
			}
			return;
		}
		if !matches!(self.waiting, Some(Release::Say(_) | Release::Step(_))) || !self.dir.join("release").exists() {
			return;
		}
		match self.waiting.take() {
			Some(Release::Say(text)) => self.answer(&text),
			Some(Release::Step(text)) => {
				if self.dir.join("current-model-only").exists() {
					let mut options = self.options();
					if let Some(choices) = options[0]["options"].as_array_mut() {
						choices.retain(|choice| choice["value"] == self.model);
					}
					self.update(json!({"sessionUpdate": "config_option_update", "configOptions": options}));
				}
				self.step("looking again");
				self.answer(&text);
			}
			_ => {}
		}
	}

	/// Start a `sleep` in the agent's process group, record it in
	/// `child.pid`, and wait until cancelled.
	fn hang(&mut self) {
		match Command::new("sleep").arg("300").stdin(Stdio::null()).spawn() {
			Ok(child) => {
				CHILD.store(child.id(), Ordering::SeqCst);
				write(&self.dir.join("child.pid"), &child.id().to_string());
			}
			Err(error) => directives::fail("cannot start sleep", error),
		}
		self.waiting = Some(Release::Never);
	}

	/// Hand the task `find the loop` to the subagent `scout`, as Claude Code
	/// does: announce the subagent, message it the task, let it take the step
	/// `peeking` and say its words in a session of its own, report it idle,
	/// and take its answer `it is in retry.rs` as its message back. Then
	/// answer with `text`.
	fn subagent(&mut self, text: &str) {
		let (child, step) = (self.name("s"), self.name("t"));
		let (task, said) = (self.name("m"), self.name("a"));
		let words = |text: &str| json!([{"type": "text", "text": text}]);
		self.work_update(
			json!({"sessionUpdate": "subagent_update", "sessionId": child, "title": "scout",
			"description": "explorer", "state": {"state": "running"}}),
		);
		self.update_in(&child, json!({"sessionUpdate": "state_update", "state": "running"}));
		// The task as the parent sent it and as the child received it, each
		// naming the other's copy.
		let parent = self.session.clone();
		let handed = |copy: &str| {
			json!({"sessionUpdate": "session_message", "messageId": task, "senderSessionId": parent,
				"recipientSessionId": child, "content": words("find the loop"), copy: task})
		};
		self.work_update(handed("recipientMessageId"));
		self.update_in(&child, handed("senderMessageId"));
		self.update_in(
			&child,
			json!({"sessionUpdate": "config_option_update", "configOptions": [{"configId": "agent", "name": "Agent",
			"type": "select", "currentValue": "scout", "options": [{"value": "scout", "name": "scout"}]}]}),
		);
		for status in ["in_progress", "completed"] {
			self.update_in(
				&child,
				json!({"sessionUpdate": "tool_call_update", "toolCallId": step, "title": "peeking",
				"kind": "other", "status": status}),
			);
			if text == "crash" {
				crash();
			}
		}
		self.update_in(
			&child,
			json!({"sessionUpdate": "agent_message_chunk", "messageId": said,
			"content": {"type": "text", "text": "it is in retry.rs"}}),
		);
		self.work_update(json!({"sessionUpdate": "subagent_update", "sessionId": child,
			"state": {"state": "idle", "stopReason": "end_turn"}}));
		self.update_in(
			&child,
			json!({"sessionUpdate": "state_update", "state": "idle", "stopReason": "end_turn"}),
		);
		self.work_update(
			json!({"sessionUpdate": "session_message", "messageId": format!("{task}:reply"),
			"senderSessionId": child, "recipientSessionId": self.session, "content": words("it is in retry.rs")}),
		);
		self.answer(text);
	}

	/// The work failed with an internal error of class `kind`, as an adapter
	/// reports a provider's failure.
	fn failed(&mut self, kind: &str, message: &str) {
		let error = json!({"code": -32603, "message": message, "data": {"kind": kind}});
		self.ended(json!({"state": "idle", "stopReason": "error", "error": error}));
	}

	fn stopped(&mut self, reason: &str) {
		self.ended(json!({"state": "idle", "stopReason": reason}));
	}

	/// The work went idle as `idle` says. A steer it took is answered now,
	/// after the work's `idle`, which the protocol allows.
	fn ended(&mut self, idle: Value) {
		self.origin = None;
		self.state(idle);
		for (id, inserted) in std::mem::take(&mut self.late) {
			answer(&id, json!({"messageId": inserted}));
		}
	}

	fn say(&mut self, text: &str) {
		let message = self.name("a");
		self.work_update(json!({"sessionUpdate": "agent_message_chunk", "messageId": message,
			"content": {"type": "text", "text": text}}));
	}

	/// A prompt inserted as `message`, echoed to the client.
	fn echo(&self, message: &str, params: &Value) {
		self.update(json!({"sessionUpdate": "user_message", "messageId": message, "content": params["prompt"]}));
	}

	fn state(&self, state: Value) {
		let mut update = json!({"sessionUpdate": "state_update"});
		for (name, value) in state.as_object().into_iter().flatten() {
			update[name] = value.clone();
		}
		self.update(update);
	}

	/// A new message id with `prefix`, unique in the session.
	fn name(&mut self, prefix: &str) -> String {
		self.messages += 1;
		format!("{prefix}{}.{}", self.run, self.messages)
	}

	fn work_update(&self, mut update: Value) {
		if let Some(origin) = &self.origin {
			update["_meta"]["rooms.glowcap.dev:userMessageId"] = json!(origin);
		}
		self.update(update);
	}

	fn update(&self, update: Value) {
		self.update_in(&self.session, update);
	}

	fn update_in(&self, session: &str, update: Value) {
		send(&json!({"jsonrpc": "2.0", "method": "session/update",
			"params": {"sessionId": session, "update": update}}));
	}
}

/// The text blocks of a request's `prompt`, joined.
fn text(params: &Value) -> String {
	params["prompt"]
		.as_array()
		.into_iter()
		.flatten()
		.filter_map(|block| block["text"].as_str())
		.collect::<Vec<_>>()
		.join("\n")
}

/// Whether `prompt` directs a failure for a missing sign-in, which the agent
/// gives as the prompt request's error.
fn signs_in(prompt: &str) -> bool {
	directive(prompt).is_some_and(|(key, text)| key == "fail:" && text.starts_with("auth"))
}

/// The error message of a missing sign-in, which carries the directive's
/// message as an agent's own words would, so a test can tell whether the bot
/// repeats them.
fn signed_out(prompt: &str) -> String {
	let message = directive(prompt)
		.and_then(|(_, text)| text.split_once(' ').map(|(_, message)| message.to_owned()))
		.unwrap_or_default();
	format!("sign in: {message}")
}

/// End the process mid-prompt, as an agent that crashed.
fn crash() -> ! {
	eprintln!("boom");
	std::process::exit(3);
}

fn answer(id: &Value, result: Value) {
	send(&json!({"jsonrpc": "2.0", "id": id, "result": result}));
}

fn error_with(id: &Value, code: i64, message: &str) {
	send(&json!({"jsonrpc": "2.0", "id": id, "error": {"code": code, "message": message}}));
}

fn send(message: &Value) {
	let mut out = std::io::stdout().lock();
	// best-effort: a bot that closed its end has stopped reading this run.
	let _ = writeln!(out, "{message}").and_then(|()| out.flush());
}

fn write(path: &Path, text: &str) {
	if let Err(error) = std::fs::write(path, text) {
		directives::fail(&format!("writing {}", path.display()), error);
	}
}

fn append(path: &Path, line: &str) {
	let written = std::fs::OpenOptions::new()
		.create(true)
		.append(true)
		.open(path)
		.and_then(|mut file| file.write_all(format!("{line}\n").as_bytes()));
	if let Err(error) = written {
		directives::fail(&format!("appending to {}", path.display()), error);
	}
}
