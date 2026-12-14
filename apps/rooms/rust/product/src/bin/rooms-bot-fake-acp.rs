//! A scripted stand-in for an ACP adapter, used only by the Rooms bot's
//! process tests. It speaks ACP version 2, opens or resumes a session, and
//! obeys the directive in each prompt's newest message, read by the
//! `directives` module it shares with `rooms-bot-fake-harness`:
//!
//! - `reply:<text>` answers with the text, and `exit-after-reply:<text>`
//!   answers and then exits 1.
//! - `steps:<text>` says `a draft`, runs a command step titled `looking
//!   around`, and answers with the text. `steps-then-wait:<text>` waits after
//!   that step as `wait-file:` does, then runs one titled `looking again`.
//! - `wait-file:<text>` writes `waiting.marker` and answers once a `release`
//!   file exists in the working directory. Words steered in while it waits
//!   are taken and appended to `steered.txt`, one prompt text per line.
//! - `slow-once:<text>` waits until cancelled the first time and answers the
//!   next, and `hang` waits until cancelled.
//! - `crash` writes `boom` to standard error and exits 3 mid-prompt, and
//!   `crash-once` does so once and then answers `recovered`.
//! - `fail:<kind> <message>` fails the prompt: `auth` as a missing sign-in,
//!   which refuses the prompt's request, `refused` as the agent's refusal,
//!   and any other kind as a crash. ACP
//!   names no usage limit or outage, so those stay with the stand-in harness.
//! - `long:<bytes>`, `describe-files`, `act:`, `act-quietly:`, `act-once:`,
//!   `remember:`, and `recall` answer as the stand-in harness's do.
//! - `ask-run:<path>` asks permission to run a command that names the path,
//!   and `ask-read:<path>` asks to read it. Each answers with the outcome
//!   the bot chose, as `selected <option>` or `cancelled`.
//! - `ask-color:` asks a question with the choices `red` and `blue`, and
//!   `ask-name:` asks one that takes free text. Each answers with the action
//!   and what was given, as `accept red` or `decline`.
//! - `tour:<text>` plays the whole turn the `tour` module scripts, one beat
//!   at a time, and ends its answer with the text.
//!
//! A directive the stand-in harness alone obeys, such as `subagent:`, exits
//! the agent with status 2, so a test that needs it names that harness. A
//! prompt with no directive is answered with `no directive`.
//!
//! An asked request waits for the bot's answer, and `session/cancel` ends its
//! prompt as cancelled. Every answer is appended to `answers.log`.
//!
//! A `refuse-resume` file in the working directory makes `session/resume`
//! answer with an error. An empty file answers as an adapter does for a
//! session it cannot find (`-32002`), and a file holding a number answers
//! with that error code, as an adapter does when its agent will not start.
//! A `mismatch-resume` file makes the resume response name another session.
//! `session/cancel` ends a waiting prompt as cancelled and appends a line to
//! `cancelled.log`, and `session/close` appends the session to `closed.log`.
//! A `hold-close` file leaves `session/close` unanswered, so the bot closes
//! the process by its grace. A `hold-resume` file leaves `session/resume`
//! unanswered and writes `resume-held`, so the session never opens.
//!
//! A `quiet-resume` file omits settings and other reports on resume.
//! A new or resumed session reports one setting, `model`, whose choices are `small`
//! and `large`, a `review` command, and its context use. A setting change is
//! appended to `set.log` as the setting's id and its value as JSON, and
//! answered with the settings it leaves, or refused for a value not offered.
//! A `lose-set-answer` file makes it exit after taking a setting change.
//! A `current-model-only` file withdraws the other model from the menu
//! when `steps-then-wait:` resumes.
//!
//! It offers a system prompt, appended or in place of its own, and prompt
//! delivery's `steer`. An opening that asks for a `mode` setting opens in
//! that mode and reports it among its settings. It echoes each
//! prompt as a `user_message`, reports a resumed session's state before
//! answering the resume, refuses any other delivery as invalid params, and
//! answers a steer only after the work it joined ends. State lives in the working directory: `runs.log` gains a line per
//! start, `harness.pid` and `environment.txt` record the process,
//! `opened.txt` names how the last run opened its session (`new` or `resume
//! <id>`), `opens.log` gains a line per opening as `new <id>` or `resume
//! <id>`, `settings.txt` holds the system prompt that opening carried,
//! `prompt.txt` holds the last prompt's text, `prompts.log` gains a line per
//! prompt, and `continued.txt` says whether that prompt continued a session
//! an earlier prompt or run had.
#[path = "rooms-bot-fake/directives.rs"]
mod directives;
#[path = "rooms-bot-fake/tour.rs"]
mod tour;

use directives::{
	act, describe_files, directive, long_answer, recall, record_environment, remember, second_choice, wait_for,
};
use serde_json::{Value, json};
use std::{
	collections::VecDeque,
	io::{BufRead, Write},
	path::Path,
	sync::mpsc,
	time::{Duration, Instant},
};

/// How long the agent lives at most, so a test that fails never leaves one
/// running, even while a directive blocks the agent's work.
const SELF_DEADLINE: Duration = Duration::from_secs(120);

fn main() {
	std::thread::spawn(|| {
		std::thread::sleep(SELF_DEADLINE);
		directives::fail("fake acp", "self-deadline reached");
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
				json!({"protocolVersion": 2, "info": {"name": "fake-acp", "version": "1"},
					"_meta": {"rooms.glowcap.dev:workOrigins": true},
					"capabilities": {"session": {"systemPrompt": {"mode": {"override": {}}}, "mcp": {"stdio": {}},
						"prompt": {"delivery": {"steer": {}}}}}}),
			),
			Some("session/new") => {
				self.session = format!("fa4e0000-0000-4000-8000-{:012x}", self.run);
				write(&self.dir.join("opened.txt"), "new");
				append(&self.dir.join("opens.log"), &format!("new {}", self.session));
				self.record_settings(params);
				answer(&id, json!({"sessionId": self.session, "configOptions": self.options()}));
				self.reported();
			}
			Some("session/set_config_option") => {
				append(
					&self.dir.join("set.log"),
					&format!(
						"{} {}",
						params["configId"].as_str().unwrap_or_default(),
						params["value"]
					),
				);
				match params["value"].as_str() {
					Some(value @ ("small" | "large")) if params["configId"] == "model" => {
						self.model = value.to_owned();
						if self.dir.join("lose-set-answer").exists() {
							crash();
						}
						answer(&id, json!({"configOptions": self.options()}));
					}
					_ => error(&id, "no such value"),
				}
			}
			Some("session/resume") if let Ok(refusal) = std::fs::read_to_string(self.dir.join("refuse-resume")) => {
				match refusal.trim().parse::<i64>() {
					Ok(code) => error_with(&id, code, "the adapter could not start its agent"),
					Err(_) => error(&id, "no such session"),
				}
			}
			Some("session/resume") if self.dir.join("hold-resume").exists() => {
				write(&self.dir.join("resume-held"), "");
			}
			Some("session/resume") => {
				self.session = params["sessionId"].as_str().unwrap_or_default().to_owned();
				write(&self.dir.join("opened.txt"), &format!("resume {}", self.session));
				append(&self.dir.join("opens.log"), &format!("resume {}", self.session));
				self.record_settings(params);
				self.state(json!({"state": "idle"}));
				let quiet = self.dir.join("quiet-resume").exists();
				let mut resumed = if quiet {
					json!({})
				} else {
					json!({"configOptions": self.options()})
				};
				if self.dir.join("mismatch-resume").exists() {
					resumed["sessionId"] = json!("different-session");
				}
				answer(&id, resumed);
				if !quiet {
					self.reported();
				}
			}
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
				if self.waiting.take().is_some() || std::mem::take(&mut self.asking) {
					self.stopped("cancelled");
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

	/// What an opened or resumed session reports of itself: its commands and
	/// how much of its context it uses.
	fn reported(&mut self) {
		self.update(
			json!({"sessionUpdate": "available_commands_update", "availableCommands": [
			{"name": "review", "description": "Review the changes"}]}),
		);
		self.update(json!({"sessionUpdate": "usage_update", "used": 250, "size": 1000}));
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
			"fail:" if text.split_whitespace().next() == Some("refused") => self.stopped("refusal"),
			"fail:" => crash(),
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
			"hang" => self.waiting = Some(Release::Never),
			"wait-file:" => {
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
				self.ask_question("Which color?", color, message_id);
			}
			"ask-name:" => self.ask_question("Name the release", json!({"type": "string"}), message_id),
			"tour:" => {
				let tag = self.name("t");
				self.waiting = Some(Release::Tour(tour::tour(&tag, &text).into(), Instant::now()));
			}
			key => directives::fail("only the stand-in harness obeys", key),
		}
	}

	/// Whether the open session was resumed rather than made new.
	fn resumed(&self) -> bool {
		std::fs::read_to_string(self.dir.join("opened.txt")).is_ok_and(|opened| opened.starts_with("resume"))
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

	/// The system prompt an opening request carried, kept in `settings.txt`.
	fn record_settings(&mut self, params: &Value) {
		self.prompts = 0;
		let system = params
			.pointer("/systemPrompt/content/0/text")
			.and_then(Value::as_str)
			.unwrap_or_default();
		write(&self.dir.join("settings.txt"), system);
		let asked = params["configOptions"].as_array().into_iter().flatten();
		self.mode = asked
			.filter(|option| option["configId"] == "mode")
			.find_map(|option| option["value"].as_str())
			.map(str::to_owned);
	}

	fn ask_permission(&mut self, kind: &str, title: &str, path: &str, message_id: &str) {
		self.asking = true;
		let tool_call_id = self.name("t");
		send(
			&json!({"jsonrpc": "2.0", "id": "ask", "method": "session/request_permission", "params": {
				"sessionId": self.session,
				"title": title,
				"_meta": {"rooms.glowcap.dev:userMessageId": message_id},
				"subject": {"type": "tool_call", "toolCall": {
					"toolCallId": tool_call_id, "kind": kind, "locations": [{"path": path}]
				}},
				"options": [
					{"optionId": "yes", "name": "Allow", "kind": "allow_once"},
					{"optionId": "always", "name": "Always allow", "kind": "allow_always"},
					{"optionId": "no", "name": "Reject", "kind": "reject_once"},
				],
			}}),
		);
	}

	fn ask_question(&mut self, message: &str, field: Value, message_id: &str) {
		self.asking = true;
		send(
			&json!({"jsonrpc": "2.0", "id": "ask", "method": "elicitation/create", "params": {
				"sessionId": self.session,
				"mode": "form",
				"message": message,
				"_meta": {"rooms.glowcap.dev:userMessageId": message_id},
				"requestedSchema": {"type": "object", "properties": {"answer": field}, "required": ["answer"]},
			}}),
		);
	}

	/// The bot's answer to the request the agent made, which ends the work
	/// that waited on it.
	fn answered(&mut self, message: &Value) {
		let result = &message["result"];
		let said = if let Some(outcome) = result.pointer("/outcome/outcome").and_then(Value::as_str) {
			match result.pointer("/outcome/optionId").and_then(Value::as_str) {
				Some(option) => format!("{outcome} {option}"),
				None => outcome.to_owned(),
			}
		} else if let Some(action) = result["action"].as_str() {
			match result.pointer("/content/answer").and_then(Value::as_str) {
				Some(given) => format!("{action} {given}"),
				None => action.to_owned(),
			}
		} else {
			format!("error {}", message["error"]["code"])
		};
		append(&self.dir.join("answers.log"), &said);
		if std::mem::take(&mut self.asking) {
			self.answer(&said);
		}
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

	/// The work stopped for `reason`. A steer it took is answered now, after
	/// the work's `idle`, which the protocol allows.
	fn stopped(&mut self, reason: &str) {
		self.origin = None;
		self.state(json!({"state": "idle", "stopReason": reason}));
		for (id, inserted) in std::mem::take(&mut self.late) {
			answer(&id, json!({"messageId": inserted}));
		}
	}

	fn say(&mut self, text: &str) {
		let message = self.name("a");
		self.work_update(json!({"sessionUpdate": "agent_message_chunk", "messageId": message,
			"content": {"type": "text", "text": text}}));
	}

	/// The session's settings.
	fn options(&self) -> Value {
		let mut options = vec![
			json!({"configId": "model", "name": "Model", "category": "model", "type": "select", "currentValue": self.model, "options": [
			{"value": "small", "name": "Small"}, {"value": "large", "name": "Large"}]}),
		];
		if let Some(mode) = &self.mode {
			options.push(
				json!({"configId": "mode", "name": "Mode", "category": "mode", "type": "select",
				"currentValue": mode, "options": [{"value": mode, "name": mode}]}),
			);
		}
		Value::Array(options)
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
		send(&json!({"jsonrpc": "2.0", "method": "session/update",
			"params": {"sessionId": self.session, "update": update}}));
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

fn error(id: &Value, message: &str) {
	error_with(id, -32002, message);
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
		eprintln!("fake acp: writing {}: {error}", path.display());
		std::process::exit(2);
	}
}

fn append(path: &Path, line: &str) {
	let written = std::fs::OpenOptions::new()
		.create(true)
		.append(true)
		.open(path)
		.and_then(|mut file| file.write_all(format!("{line}\n").as_bytes()));
	if let Err(error) = written {
		eprintln!("fake acp: appending to {}: {error}", path.display());
		std::process::exit(2);
	}
}
