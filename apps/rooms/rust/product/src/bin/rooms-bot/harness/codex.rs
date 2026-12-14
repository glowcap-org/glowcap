//! Codex, driven as `codex exec --json`. Each conversation gets its own
//! `CODEX_HOME` holding only a link to the operator's sign-in, which drops
//! the operator's configuration, instruction files, hooks, and MCP servers.
//! The prompt travels on stdin.
use super::{
	Act, FailureKind, Harness, Invocation, Permission, Prepare, Signal, Stdin, Step, Tool, Turn,
	lines::{self, exit_detail, resumable, session, str_at},
};
use std::{ffi::OsString, path::PathBuf};

/// What Codex says when the account cannot use the requested model.
const MODEL_REFUSAL: &str = "is not supported when using Codex with a ChatGPT account";

/// The Codex adapter.
pub struct Codex {
	/// The operator's sign-in file, when its directory could be found.
	auth: Option<PathBuf>,
	rooms: Option<super::mcp::Server>,
}

impl Codex {
	pub fn new(auth: Option<PathBuf>, rooms: Option<super::mcp::Server>) -> Self {
		Self { auth, rooms }
	}

	/// Find the sign-in the way Codex does: `CODEX_HOME`, else `~/.codex`.
	/// This reads the environment once when `serve` builds the adapter.
	pub fn from_environment(rooms: Option<super::mcp::Server>) -> Self {
		let home = std::env::var_os("CODEX_HOME")
			.map(PathBuf::from)
			.or_else(|| std::env::var_os("HOME").map(|home| PathBuf::from(home).join(".codex")));
		Self::new(home.map(|home| home.join("auth.json")), rooms)
	}
}

/// A string as a TOML basic string, the form a `-c` override takes.
pub(super) fn toml_string(text: &str) -> String {
	// JSON escapes everything TOML requires except DEL.
	serde_json::Value::from(text).to_string().replace('\u{7f}', "\\u007f")
}

/// The script a command runs, as a reader asked for it. Codex runs each
/// command as `<shell> -lc <script>`, quoted for a POSIX shell, so a command
/// in that form shows its script, and any other shows whole.
fn script(command: &str) -> String {
	unwrapped(command).unwrap_or_else(|| command.to_owned())
}

fn unwrapped(command: &str) -> Option<String> {
	let (shell, rest) = command.split_once(' ')?;
	let name = shell.rsplit('/').next()?;
	if !matches!(name, "sh" | "bash" | "zsh" | "dash" | "ksh") {
		return None;
	}
	unquoted(rest.strip_prefix("-lc ").or_else(|| rest.strip_prefix("-c "))?)
}

/// One shell word as quoting for a POSIX shell writes it: single-quoted runs,
/// the quote between them as `\'` or `"'"`, and characters no shell reads
/// specially. Anything else is a word this does not read.
fn unquoted(word: &str) -> Option<String> {
	let plain = |c: char| c.is_ascii_alphanumeric() || "_@%+=:,./-".contains(c);
	let mut script = String::with_capacity(word.len());
	let mut rest = word;
	while let Some(c) = rest.chars().next() {
		if let Some(quoted) = rest.strip_prefix('\'') {
			let (run, after) = quoted.split_once('\'')?;
			script.push_str(run);
			rest = after;
		} else if let Some(after) = rest.strip_prefix("\\'").or_else(|| rest.strip_prefix("\"'\"")) {
			script.push('\'');
			rest = after;
		} else {
			rest = rest.strip_prefix(c).filter(|_| plain(c))?;
			script.push(c);
		}
	}
	Some(script)
}

/// What a Codex failure message means. Codex gives only text, so the kind
/// comes from the model refusal's recorded wording, from an HTTP status the
/// text names first as `status <number>` or `status: <number>`, which
/// `status_kind` maps, or from Codex's usage-limit and out-of-credits
/// wording. Running out of credits is a usage limit, because either way
/// the operator acts on the account and not the bot. Anything else is a
/// crash, and the room and `status` read only fixed words for it. A
/// signed-out Codex ends its turn with `turn.failed` and the message
/// `unexpected status 401 Unauthorized: ...`, which the status names.
fn kind(message: &str) -> FailureKind {
	if message.contains(MODEL_REFUSAL) {
		return FailureKind::Declined;
	}
	if ["usage limit", "usage_limit_reached", "out of credits"]
		.iter()
		.any(|words| message.contains(words))
	{
		return FailureKind::UsageLimit;
	}
	// Codex leads with the status it reports, and a body after it may say
	// "status" in other ways, so the first one that names a number decides.
	message
		.split("status")
		.skip(1)
		.find_map(|rest| {
			let rest = rest.trim_start_matches(':').trim_start();
			let digits: String = rest.chars().take_while(char::is_ascii_digit).collect();
			digits.parse::<u64>().ok()
		})
		.and_then(super::lines::status_kind)
		.unwrap_or(FailureKind::Crash)
}

impl Harness for Codex {
	fn name(&self) -> &'static str {
		"codex"
	}

	fn program(&self) -> OsString {
		"codex".into()
	}

	fn supports(&self, permission: Permission, _home: &std::path::Path) -> Result<(), String> {
		if self.auth.is_none() {
			return Err("the Codex sign-in cannot be found. Set HOME or CODEX_HOME".into());
		}
		match permission {
			Permission::Full => Ok(()),
			// The workspace-write sandbox confines writes but not reads, so a
			// safe run could still read the bot's session link, and its network
			// lock stops the glowcap actions from reaching the session.
			Permission::Safe => Err(
				"Codex cannot be held to its working directory, because its sandbox confines writes but not reads. \
				 Use --permission full, in a container or as a separate user if the machine matters"
					.into(),
			),
		}
	}

	/// The same arguments serve both permissions because `supports` refuses a
	/// safe run before any turn starts.
	fn invocation(&self, turn: &Turn<'_>) -> Invocation {
		let home = turn.state.to_path_buf();
		let resume = resumable(turn.session);
		let mut args: Vec<OsString> = vec!["exec".into(), "-C".into(), turn.workdir.into()];
		if resume.is_some() {
			args.push("resume".into());
		}
		args.extend(["--json", "--skip-git-repo-check", "--strict-config"].map(OsString::from));
		if resume.is_none() {
			args.push("--ignore-rules".into());
		}
		if let Some(model) = turn.model {
			args.extend(["-m".into(), model.into()]);
		}
		args.push("--dangerously-bypass-approvals-and-sandbox".into());
		args.extend([
			"-c".into(),
			format!("developer_instructions={}", toml_string(turn.system)).into(),
		]);
		if turn.permission == Permission::Full
			&& let Some(rooms) = &self.rooms
		{
			args.extend(["-c".into(), rooms.codex().into()]);
		}
		if let Some(session) = &resume {
			args.push(session.into());
		}
		let mut prepare = vec![Prepare::Dir(home.clone())];
		if let Some(auth) = &self.auth {
			prepare.push(Prepare::Link {
				target: auth.clone(),
				at: home.join("auth.json"),
			});
		}
		Invocation {
			program: self.program(),
			args,
			env: vec![("CODEX_HOME".into(), home.into())],
			stdin: Stdin::Prompt(turn.prompt.to_owned()),
			prepare,
			resume,
		}
	}

	/// Messages arrive whole and nothing marks the last one as final, so each
	/// is prose that replaces the one before. A clean exit promotes the last to
	/// the answer. A command is a run from its start to its end, which fails
	/// unless it exited 0 and holds what it printed. Every other line yields
	/// nothing, and a failure line outranks any text. Resuming an unknown but
	/// well-formed id starts a new thread, so the thread id is always reported
	/// for the runner to compare with the requested one.
	fn read(&self, text: &str) -> Vec<Signal> {
		let Some(line) = lines::parse(text) else {
			return Vec::new();
		};
		match str_at(&line, "/type") {
			Some("thread.started") => session(str_at(&line, "/thread_id")).into_iter().collect(),
			Some(at @ ("item.started" | "item.completed"))
				if str_at(&line, "/item/type") == Some("command_execution") =>
			{
				let key = str_at(&line, "/item/id").map(str::to_owned);
				let act = match (at, key, str_at(&line, "/item/command")) {
					("item.started", Some(key), Some(command)) => Act::Begin {
						key,
						tool: Tool::Run {
							command: script(command),
						},
					},
					("item.completed", Some(key), _) => Act::End {
						key,
						failed: line.pointer("/item/exit_code").and_then(serde_json::Value::as_i64) != Some(0),
						result: str_at(&line, "/item/aggregated_output").unwrap_or_default().to_owned(),
						cut: false,
					},
					_ => lines::raw(&line, text.to_owned()),
				};
				vec![Signal::Step(Step::of(act))]
			}
			Some("item.completed") if str_at(&line, "/item/type") == Some("agent_message") => {
				str_at(&line, "/item/text")
					.map(|message| Signal::Step(Step::of(Act::Prose(message.to_owned()))))
					.into_iter()
					.collect()
			}
			Some("turn.failed") => {
				let message = str_at(&line, "/error/message").unwrap_or("the turn failed");
				vec![Signal::Failure(kind(message), message.to_owned())]
			}
			_ => Vec::new(),
		}
	}

	/// Unclassified failed exits are crashes.
	fn exit(&self, code: Option<i32>, stderr_tail: &str) -> Option<(FailureKind, String)> {
		(code != Some(0)).then(|| (kind(stderr_tail), exit_detail(code, stderr_tail)))
	}

	fn resume_missing_at_exit(&self, asked: &str, code: Option<i32>, stderr_tail: &str) -> bool {
		code == Some(1)
			&& stderr_tail.lines().any(|line| {
				line.strip_prefix("Error: thread/resume: no rollout found for thread id ")
					.and_then(|rest| rest.strip_suffix(" (code -32600)"))
					== Some(asked)
			})
	}
}

#[cfg(test)]
mod tests;
