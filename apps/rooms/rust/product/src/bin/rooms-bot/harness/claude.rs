//! Claude Code, driven as `claude -p --output-format stream-json`. Every run
//! uses `--safe-mode`, which drops the operator's hooks, MCP servers, plugins,
//! and instruction files and keeps the sign-in, and reads settings only from
//! the operator's user settings, never from a `.claude` directory the agent
//! could write in its working directory. A turn reads messages on stdin, the
//! prompt first, and a scheduled check-in reads its prompt alone. The bot's
//! instructions travel in a file beside the conversation's state.
use super::{
	Act, Edit, FailureKind, Harness, Invocation, Messages, Permission, Prepare, Signal, Stdin, Step, Tool, Turn,
	lines::{self, exit_detail, resumable, session, status_kind, str_at},
};
use rooms_application::live::transcript::{Item, ItemState};
use serde_json::Value;
use std::path::{Path, PathBuf};

/// The tools a safe run offers. Each is limited by an allow rule below.
const SAFE_TOOLS: &str = "Read,Write,Edit,Bash";
/// The file in the conversation's state that holds the bot's instructions.
const SYSTEM_FILE: &str = "system.md";
/// What a safe run may never write, even inside its working directory: the
/// project settings a later run would otherwise read.
const SAFE_DENIED: [&str; 2] = ["Write(./.claude/**)", "Edit(./.claude/**)"];

/// The Claude Code adapter. A safe run may run the bot's own actions through
/// the executable at `glowcap`.
pub struct Claude {
	glowcap: PathBuf,
}

impl Claude {
	pub fn new(glowcap: &Path) -> Self {
		Self {
			glowcap: glowcap.to_owned(),
		}
	}

	/// The allow rules of a safe run. File tools take the path-scoped form,
	/// because a bare `Write` rule is not confined to the working directory:
	/// `./**` is the working directory, and `//<path>/**` the absolute home.
	/// The shell may run only the bot's own actions, never another glowcap
	/// command, because those can reach other sessions and other files.
	fn safe_rules(glowcap: &str, home: &str, inbox: Option<&Path>) -> Vec<String> {
		let mut rules = Vec::new();
		for tool in ["Read", "Write", "Edit"] {
			rules.push(format!("{tool}(./**)"));
		}
		for tool in ["Read", "Write", "Edit"] {
			rules.push(format!("{tool}(/{home}/**)"));
		}
		if let Some(inbox) = inbox {
			rules.push(format!("Read(/{}/**)", inbox.display()));
		}
		for verb in crate::bot::act::Verb::ALL.map(crate::bot::act::Verb::name) {
			rules.push(format!("Bash({glowcap} apps rooms bot {verb})"));
			rules.push(format!("Bash({glowcap} apps rooms bot {verb} *)"));
		}
		rules
	}
}

/// Characters a permission rule reads as more than a path: parentheses end
/// the rule, and the rest are pattern syntax that widens it, so a home at
/// `/bots/[ab]/home` would also match another bot's home.
const RULE_SYNTAX: [char; 11] = ['(', ')', '*', '?', '[', ']', '{', '}', '\\', '!', '#'];

/// A path a permission rule holds exactly: text with none of [`RULE_SYNTAX`].
fn rule_path(what: &str, path: &Path) -> Result<(), String> {
	match path.to_str() {
		Some(text) if !text.contains(RULE_SYNTAX) => Ok(()),
		_ => Err(format!(
			"the {what} {} cannot be written as a permission rule. Use a path without any of {}",
			path.display(),
			RULE_SYNTAX.iter().collect::<String>()
		)),
	}
}

/// What a failure's error name and status mean. The names and the 404 are what
/// the model and sign-in failures reported. A rate limit is recognized only
/// by its 429 status and a service outage by 5xx. Any other
/// name stays a crash until a recorded run shows its shape.
fn kind(error: Option<&str>, status: Option<u64>) -> FailureKind {
	match (error, status) {
		(Some("authentication_failed"), _) => FailureKind::SignIn,
		(Some("model_not_found"), _) | (_, Some(404)) => FailureKind::Declined,
		(_, Some(status)) => status_kind(status).unwrap_or(FailureKind::Crash),
		_ => FailureKind::Crash,
	}
}

fn text_of(block: &Value) -> Option<&str> {
	str_at(block, "/text").filter(|text| !text.is_empty())
}

/// The tool a use of a Claude Code tool is, or none when the tool is not one
/// of the kinds a reader tells apart or its input lacks the field that kind
/// needs. A notebook edit is read as a write of the cell's new source.
fn tool(name: &str, input: &Value) -> Option<Tool> {
	let text = |field: &str| input.get(field).and_then(Value::as_str).map(str::to_owned);
	Some(match name {
		"Read" => Tool::Read {
			path: text("file_path")?,
		},
		"Edit" => Tool::Edit {
			path: text("file_path")?,
			edit: Edit::Replace {
				old: text("old_string")?,
				new: text("new_string")?,
			},
		},
		"Write" => Tool::Edit {
			path: text("file_path")?,
			edit: Edit::Write {
				content: text("content")?,
			},
		},
		"NotebookEdit" => Tool::Edit {
			path: text("notebook_path")?,
			edit: Edit::Write {
				content: text("new_source")?,
			},
		},
		"Grep" | "Glob" => Tool::Search {
			pattern: text("pattern")?,
		},
		"Bash" => Tool::Run {
			command: text("command")?,
		},
		"WebFetch" => Tool::Fetch { target: text("url")? },
		"WebSearch" => Tool::Fetch { target: text("query")? },
		// A subagent run in the background ends its tool use as it starts,
		// so its later steps cannot be told apart.
		"Agent" => Tool::Agent {
			name: text("subagent_type"),
			summary: text("description"),
			task: text("prompt")?,
			steps_named: input.get("run_in_background").and_then(Value::as_bool) != Some(true),
		},
		_ => return None,
	})
}

/// The checklist `TodoWrite` holds, or none when any item is not a text with a
/// state this adapter has recorded, so nothing is guessed.
fn checklist(input: &Value) -> Option<Vec<Item>> {
	input
		.get("todos")?
		.as_array()?
		.iter()
		.map(|todo| {
			let state = match str_at(todo, "/status")? {
				"pending" => ItemState::Pending,
				"in_progress" => ItemState::Active,
				"completed" => ItemState::Done,
				_ => return None,
			};
			Some(Item {
				text: str_at(todo, "/content")?.to_owned(),
				state,
			})
		})
		.collect()
}

/// A `tool_use` block. One that lacks an id or a name has no pair, so it stays
/// raw.
fn used(block: &Value) -> Act {
	let (Some(key), Some(name)) = (str_at(block, "/id"), str_at(block, "/name")) else {
		return lines::raw(block, block.to_string());
	};
	let input = block.get("input");
	if name == "TodoWrite"
		&& let Some(items) = input.and_then(checklist)
	{
		return Act::Plan {
			key: Some(key.to_owned()),
			items,
		};
	}
	let tool = input
		.and_then(|input| tool(name, input))
		.unwrap_or_else(|| Tool::Other {
			name: name.to_owned(),
			input: input.map_or_else(String::new, Value::to_string),
		});
	Act::Begin {
		key: key.to_owned(),
		tool,
	}
}

/// A `tool_result` block, which ends the tool use it names.
fn ended(block: &Value) -> Act {
	let Some(key) = str_at(block, "/tool_use_id") else {
		return lines::raw(block, block.to_string());
	};
	let result = lines::returned(block.get("content"));
	Act::End {
		key: key.to_owned(),
		failed: block.get("is_error").and_then(Value::as_bool) == Some(true),
		result: report(&result).unwrap_or(result),
		cut: false,
	}
}

/// The line that opens the frame Claude Code puts around what a subagent
/// hands back.
const HAND_BACK: &str = "[Subagent hand-back]";

/// The report a subagent handed back, without the frame around it, or none
/// when `result` has no such frame. The frame's notes for the agent start at
/// the start of a line, and every line of the report is indented by two
/// spaces.
fn report(result: &str) -> Option<String> {
	let mut lines = result.lines();
	lines.find(|line| line.starts_with(HAND_BACK))?;
	let report: Vec<&str> = lines
		.take_while(|line| line.is_empty() || line.starts_with("  "))
		.map(|line| line.strip_prefix("  ").unwrap_or(line))
		.collect();
	Some(report.join("\n").trim_end().to_owned())
}

/// The steps of a message's content blocks. A text block with no text and a
/// thinking block with no thinking carry nothing to show, and the signature a
/// thinking block may hold is the harness's own. A block of any other kind is
/// raw, so nothing it carries is dropped. Blocks of a subagent name the tool
/// use that began it.
fn steps(line: &Value, blocks: &[Value], block: impl Fn(&Value) -> Option<Act>) -> Vec<Signal> {
	let parent = str_at(line, "/parent_tool_use_id");
	blocks
		.iter()
		.filter_map(block)
		.map(|act| Signal::Step(Step::of(act).within(parent)))
		.collect()
}

fn assistant(line: &Value) -> Vec<Signal> {
	let blocks = line.pointer("/message/content").and_then(Value::as_array);
	let blocks = blocks.map_or(&[][..], Vec::as_slice);
	if let Some(error) = str_at(line, "/error") {
		let status = line.get("api_error_status").and_then(Value::as_u64);
		let detail = blocks.iter().find_map(text_of).unwrap_or(error);
		return vec![Signal::Failure(kind(Some(error), status), detail.to_owned())];
	}
	steps(line, blocks, |block| match str_at(block, "/type") {
		Some("text") => text_of(block).map(|text| Act::Prose(text.to_owned())),
		Some("thinking") => str_at(block, "/thinking")
			.filter(|text| !text.is_empty())
			.map(|text| Act::Reasoning(text.to_owned())),
		Some("tool_use") => Some(used(block)),
		_ => Some(lines::raw(block, block.to_string())),
	})
}

/// The `user` lines of a run hold the results of its tool uses. A text block
/// is the prompt a subagent was given, which its tool use already holds.
fn user(line: &Value) -> Vec<Signal> {
	let blocks = line.pointer("/message/content").and_then(Value::as_array);
	let blocks = blocks.map_or(&[][..], Vec::as_slice);
	steps(line, blocks, |block| match str_at(block, "/type") {
		Some("tool_result") => Some(ended(block)),
		Some("text") => None,
		_ => Some(lines::raw(block, block.to_string())),
	})
}

/// One message for a run that reads `--input-format stream-json`.
fn say(id: &str, text: &str) -> String {
	lines::line(&serde_json::json!({
		"type": "user",
		"message": {"role": "user", "content": text},
		"parent_tool_use_id": null,
		"uuid": id,
	}))
}

/// The `result` line ends an answer and names the messages it answered. One
/// that names none answered every message that had started. Its
/// subtype says `success` even for a failed model call, so only `is_error`
/// tells the two apart.
fn result(line: &Value) -> Vec<Signal> {
	let answered = line
		.get("user_message_uuids")
		.and_then(Value::as_array)
		.map(|ids| ids.iter().filter_map(Value::as_str).map(str::to_owned).collect());
	let mut signals = outcome(line);
	signals.push(Signal::Answered(answered));
	signals
}

fn outcome(line: &Value) -> Vec<Signal> {
	let text = str_at(line, "/result");
	match line.get("is_error").and_then(Value::as_bool) {
		Some(false) => text.map(|text| Signal::Final(text.to_owned())).into_iter().collect(),
		Some(true) => {
			let status = line.get("api_error_status").and_then(Value::as_u64);
			let detail = str_at(line, "/errors/0")
				.or(text)
				.unwrap_or("the harness reported an error");
			if str_at(line, "/subtype") == Some("error_during_execution")
				&& let Some(session) = str_at(line, "/session_id")
				&& str_at(line, "/errors/0")
					.and_then(|error| error.strip_prefix("No conversation found with session ID: "))
					== Some(session)
			{
				return vec![Signal::ResumeMissing {
					session: session.to_owned(),
					detail: detail.to_owned(),
				}];
			}
			let sign_in = text.is_some_and(|text| text.contains("Please run /login"));
			let kind = if sign_in {
				FailureKind::SignIn
			} else {
				kind(None, status)
			};
			vec![Signal::Failure(kind, detail.to_owned())]
		}
		None => Vec::new(),
	}
}

impl super::ScheduledHarness for Claude {
	fn scheduled_invocation(&self, turn: &Turn<'_>) -> Invocation {
		let mut args: Vec<std::ffi::OsString> = [
			"-p",
			"--output-format",
			"stream-json",
			"--verbose",
			"--safe-mode",
			"--restricted",
			"--strict-mcp-config",
			"--settings",
			r#"{"disableAllHooks":true}"#,
			"--disable-slash-commands",
			"--no-chrome",
			"--no-session-persistence",
			"--permission-mode",
			"dontAsk",
			"--permission-prompts",
			"none",
			"--tools",
			"",
			"--system-prompt",
			turn.system,
		]
		.map(Into::into)
		.into();
		if let Some(model) = turn.model {
			args.extend(["--model".into(), model.into()]);
		}
		Invocation {
			program: self.program(),
			args,
			env: vec![],
			stdin: Stdin::Prompt(turn.prompt.into()),
			prepare: vec![],
			resume: None,
		}
	}
}

impl Harness for Claude {
	fn scheduled(&self) -> Option<&dyn super::ScheduledHarness> {
		Some(self)
	}
	fn name(&self) -> &'static str {
		"claude"
	}

	fn program(&self) -> std::ffi::OsString {
		"claude".into()
	}

	fn supports(&self, permission: Permission, home: &Path) -> Result<(), String> {
		if permission == Permission::Full {
			return Ok(());
		}
		rule_path("glowcap path", &self.glowcap)?;
		rule_path("bot directory", home)?;
		Ok(())
	}

	fn invocation(&self, turn: &Turn<'_>) -> Invocation {
		let system = turn.state.join(SYSTEM_FILE);
		let mut args: Vec<std::ffi::OsString> = [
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
		]
		.map(Into::into)
		.into();
		args.extend(["--append-system-prompt-file".into(), system.clone().into()]);
		if let Some(model) = turn.model {
			args.extend(["--model".into(), model.into()]);
		}
		let resume = resumable(turn.session);
		if let Some(session) = &resume {
			args.extend(["--resume".into(), session.into()]);
		}
		match turn.permission {
			Permission::Full => args.push("--dangerously-skip-permissions".into()),
			Permission::Safe => {
				args.extend(["--permission-mode".into(), "dontAsk".into()]);
				args.extend(["--tools".into(), SAFE_TOOLS.into()]);
				// Variadic, so each list ends where the next flag starts.
				args.push("--disallowedTools".into());
				args.extend(SAFE_DENIED.map(Into::into));
				args.push("--allowedTools".into());
				args.extend(
					Self::safe_rules(
						&self.glowcap.to_string_lossy(),
						&turn.home.to_string_lossy(),
						turn.inbox,
					)
					.into_iter()
					.map(Into::into),
				);
			}
		}
		Invocation {
			program: self.program(),
			args,
			env: vec![(
				"BASH_DEFAULT_TIMEOUT_MS".into(),
				crate::bot::act::CLAUDE_BASH_DEFAULT_MS.to_string().into(),
			)],
			stdin: Stdin::Exchange {
				prompt: turn.prompt.to_owned(),
				exchange: Box::new(Messages::new("", say)),
			},
			prepare: vec![
				Prepare::Dir(turn.state.to_path_buf()),
				Prepare::File {
					at: system,
					contents: turn.system.to_owned(),
				},
			],
			resume,
		}
	}

	/// Text arrives as whole blocks because partial messages are not requested,
	/// so each block replaces the one before it and the result line carries the
	/// answer. Some lines carry nothing a reader needs and yield no step. The
	/// `init` line holds the session id, which is the signal. The rate limit
	/// events are informational and never end a turn, so a non-allowed status
	/// has not been recorded and is not read as a failure. A `thinking_tokens`
	/// line counts tokens, and the `task_started`, `task_progress`, and
	/// `task_updated` lines of a task repeat what its tool use and its own
	/// lines already say. So does a `task_notification` that names no output
	/// file, because the result of the tool that ran the task follows it. One
	/// that names a file is the only word that a background task ended. A
	/// `background_tasks_changed` line lists what those lines already said. A
	/// `command_lifecycle` line says where a message this bot sent stands, and
	/// the one that says it started is the harness taking it. A line of any
	/// other type or subtype is raw.
	fn read(&self, line: &str) -> Vec<Signal> {
		let Some(parsed) = lines::parse(line) else {
			return Vec::new();
		};
		match str_at(&parsed, "/type") {
			Some("system") => match str_at(&parsed, "/subtype") {
				Some("init") => session(str_at(&parsed, "/session_id")).into_iter().collect(),
				Some(
					"thinking_tokens" | "task_started" | "task_progress" | "task_updated" | "background_tasks_changed",
				) => Vec::new(),
				Some("task_notification") if str_at(&parsed, "/output_file").is_none_or(str::is_empty) => Vec::new(),
				_ => vec![Signal::Step(Step::of(lines::raw(&parsed, line.to_owned())))],
			},
			Some("assistant") => assistant(&parsed),
			Some("user") => user(&parsed),
			Some("result") => result(&parsed),
			Some("command_lifecycle") => match (str_at(&parsed, "/state"), str_at(&parsed, "/command_uuid")) {
				(Some("started"), Some(id)) => vec![Signal::Taken(id.to_owned())],
				_ => Vec::new(),
			},
			Some("rate_limit_event") => Vec::new(),
			_ => vec![Signal::Step(Step::of(lines::raw(&parsed, line.to_owned())))],
		}
	}

	/// A model the account cannot use names itself on stderr. Other exits stay
	/// crashes until a recorded run shows an expired login or a usage limit
	/// reaching stderr.
	fn exit(&self, code: Option<i32>, stderr_tail: &str) -> Option<(FailureKind, String)> {
		if code == Some(0) {
			return None;
		}
		let kind = if stderr_tail.contains("[claude-code:unrecognized_model]") {
			FailureKind::Declined
		} else {
			FailureKind::Crash
		};
		Some((kind, exit_detail(code, stderr_tail)))
	}
}

#[cfg(test)]
mod tests;
