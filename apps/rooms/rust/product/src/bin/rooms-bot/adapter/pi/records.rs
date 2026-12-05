//! What Pi's records mean in ACP's terms: a failure as an error with its
//! class, a tool use as a tool call, and an extension's dialog as a
//! question. Each reading keeps no state. Pi's record shapes are documented
//! in its RPC reference, and the recordings under
//! `tests/bot_harness/pi/` show them.
use super::paths::{Dirs, git_headers};
use crate::bot::harness::{
	acp::{
		provider_refusal,
		rpc::{self, Refusal},
	},
	lines::{self, exit_detail, str_at},
};
use serde_json::{Value, json};

/// The records the plug reads, by their `type`. Pi writes others, which
/// carry nothing a client shows.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Record {
	Response,
	Dialog,
	AgentStart,
	MessageStart,
	MessageEnd,
	MessageUpdate,
	ToolStart,
	ToolEnd,
	RetryEnd,
	Settled,
	Queue,
	ThinkingLevel,
}

impl Record {
	pub fn named(kind: &str) -> Option<Self> {
		Some(match kind {
			"response" => Self::Response,
			"extension_ui_request" => Self::Dialog,
			"agent_start" => Self::AgentStart,
			"message_start" => Self::MessageStart,
			"message_end" => Self::MessageEnd,
			"message_update" => Self::MessageUpdate,
			"tool_execution_start" => Self::ToolStart,
			"tool_execution_end" => Self::ToolEnd,
			"auto_retry_end" => Self::RetryEnd,
			"agent_settled" => Self::Settled,
			"queue_update" => Self::Queue,
			"thinking_level_changed" => Self::ThinkingLevel,
			_ => return None,
		})
	}
}

/// What a tool use too long to read returned.
pub const CUT: &str = "(the tool's output was longer than the adapter reads)";

/// How Pi says it holds no credential for the model's provider.
const NO_KEY: &str = "No API key found";

/// What a provider error message means. Pi reports `<status>: <body>` for
/// provider errors, and the texts of an expired sign-in and of a missing
/// credential are recorded. Any other failure names no class, which the
/// error classification proposal prefers to a guess.
pub fn failure(message: &str) -> Refusal {
	let status = message
		.split_once(':')
		.and_then(|(status, _)| status.trim().parse::<u64>().ok());
	if let Some(refusal) = status.and_then(|status| provider_refusal(status, message)) {
		return refusal;
	}
	if message.contains("OAuth refresh failed") || message.contains(NO_KEY) {
		return Refusal::new(rpc::AUTH_REQUIRED, message);
	}
	Refusal::new(rpc::INTERNAL_ERROR, message)
}

/// The failure an `agent_end` reports, for a reader that keeps no state
/// between records. A run ends there only when `willRetry` is false, and its
/// last assistant message then says whether the model call failed.
pub fn ended(line: &Value) -> Option<Refusal> {
	if line.get("willRetry").and_then(Value::as_bool) == Some(true) {
		return None;
	}
	let messages = line.get("messages").and_then(Value::as_array)?;
	let last = messages
		.iter()
		.rev()
		.find(|message| str_at(message, "/role") == Some("assistant"))?;
	(str_at(last, "/stopReason") == Some("error"))
		.then(|| failure(str_at(last, "/errorMessage").unwrap_or("the model call failed")))
}

/// The failure a `message_end` reports: an assistant message that ended in
/// `error` is a model call that failed. Pi ends every run that fails this
/// way with that message, before `agent_end`, and a retry begins with
/// `agent_start`.
pub fn failed(line: &Value) -> Option<Refusal> {
	let message = line.get("message")?;
	(str_at(message, "/role") == Some("assistant") && str_at(message, "/stopReason") == Some("error"))
		.then(|| failure(str_at(message, "/errorMessage").unwrap_or("the model call failed")))
}

/// Why Pi exited. A missing key and an unknown model or provider exit 1 with
/// the reason on standard error. An unknown session and any other status
/// fail the harness.
pub fn exited(code: Option<i32>, stderr: &str) -> Refusal {
	let detail = exit_detail(code, stderr);
	if stderr.contains(NO_KEY) {
		return Refusal::new(rpc::AUTH_REQUIRED, detail);
	}
	if ["Model \"", "Unknown provider"]
		.iter()
		.any(|text| stderr.contains(text))
	{
		return Refusal::new(rpc::INTERNAL_ERROR, detail).of_kind("invalid_request");
	}
	Refusal::new(rpc::INTERNAL_ERROR, detail)
}

/// A tool use began, as the tool call that reports it. Each of Pi's own
/// tools names its kind and its subject: the file it reads or edits, named
/// absolute as Pi resolves it from `dirs`, the command it runs, or the
/// pattern it searches for. A tool this plug has not recorded, or an input
/// that lacks its subject, is a tool call of kind `other` titled with the
/// tool's name.
///
/// A use of the subagent tool of the extension Pi ships hands each of its
/// tasks to a subagent, which ACP reports as a child session. Each child is
/// announced working before the call that refers to it.
pub fn began(line: &Value, dirs: &Dirs) -> Option<Began> {
	let key = str_at(line, "/toolCallId")?;
	let name = str_at(line, "/toolName")?;
	let args = line.get("args").cloned().unwrap_or_else(|| json!({}));
	let mut call = json!({"sessionUpdate": "tool_call_update", "toolCallId": key, "status": "in_progress",
		"kind": "other", "title": name, "rawInput": args});
	let mut edits = None;
	if let Some((kind, title, path)) = subject(name, &args) {
		call["kind"] = json!(kind);
		call["title"] = json!(title);
		if let Some(path) = path.map(|path| dirs.absolute(&path)) {
			call["locations"] = json!([{"path": path}]);
			edits = (name == "edit").then_some(path);
		}
	}
	let tasks = (name == "subagent")
		.then(|| handed(&args))
		.flatten()
		.unwrap_or_default();
	let children: Vec<String> = (1..=tasks.len()).map(|n| format!("{key}/{n}")).collect();
	let mut updates: Vec<Value> = children
		.iter()
		.zip(&tasks)
		.map(|(child, (agent, task))| {
			json!({"sessionUpdate": "subagent_update", "sessionId": child, "title": agent,
				"description": task, "state": {"state": "running"}})
		})
		.collect();
	if !children.is_empty() {
		call["content"] = Value::Array(children.iter().map(|child| reference(child)).collect());
	}
	updates.push(call);
	Some(Began {
		updates,
		under_way: UnderWay { children, edits },
	})
}

/// A tool call as it began, and what its end needs of it.
pub struct Began {
	pub updates: Vec<Value>,
	pub under_way: UnderWay,
}

/// What a tool call under way holds until it ends: the child sessions it
/// refers to, and the file it edits, which Pi's end of an edit does not
/// name.
#[derive(Default)]
pub struct UnderWay {
	pub children: Vec<String>,
	pub edits: Option<String>,
}

/// The tasks a use of the subagent tool hands over, as each agent's name and
/// its task. The extension takes one task, several at once, or several in
/// turn.
fn handed(args: &Value) -> Option<Vec<(String, String)>> {
	let one = |task: &Value| Some((str_at(task, "/agent")?.to_owned(), str_at(task, "/task")?.to_owned()));
	let several = |field: &str| {
		args.get(field)
			.and_then(Value::as_array)
			.filter(|tasks| !tasks.is_empty())
	};
	match several("tasks").or_else(|| several("chain")) {
		Some(tasks) => tasks.iter().map(one).collect(),
		None => Some(vec![one(args)?]),
	}
}

/// Tool call content that refers to the session `child`.
fn reference(child: &str) -> Value {
	json!({"type": "session", "sessionId": child})
}

/// What one of Pi's own tools does, from its input: its kind, its title,
/// and the file it places the use at, as Pi was given it.
fn subject(name: &str, args: &Value) -> Option<(&'static str, String, Option<String>)> {
	let text = |field: &str| str_at(args, &format!("/{field}")).map(str::to_owned);
	Some(match name {
		"read" => {
			let path = text("path")?;
			("read", path.clone(), Some(path))
		}
		"bash" => ("execute", text("command")?, None),
		"grep" | "find" => ("search", text("pattern")?, None),
		"write" | "edit" => {
			let path = text("path")?;
			("edit", path.clone(), Some(path))
		}
		_ => return None,
	})
}

/// A tool use ended, with the text it returned. The child sessions it
/// handed tasks to are idle first, and it still refers to them. An edit
/// that succeeded carries the diff Pi made of it, which says what changed
/// only once the change is made. Pi's write does not say whether the file
/// was there before, which a diff must, so a write carries none.
pub fn finished(line: &Value, under_way: &UnderWay) -> Option<Vec<Value>> {
	let UnderWay { children, edits } = under_way;
	let key = str_at(line, "/toolCallId")?;
	let failed = line.get("isError").and_then(Value::as_bool) == Some(true);
	let text = lines::returned(line.pointer("/result/content"));
	let stop = if failed { "error" } else { "end_turn" };
	let mut updates: Vec<Value> = children
		.iter()
		.map(|child| {
			json!({"sessionUpdate": "subagent_update", "sessionId": child,
				"state": {"state": "idle", "stopReason": stop}})
		})
		.collect();
	let mut content: Vec<Value> = children.iter().map(|child| reference(child)).collect();
	if let (false, Some(path)) = (failed, edits) {
		content.extend(edited(line, path));
	}
	content.push(json!({"type": "content", "content": {"type": "text", "text": text}}));
	updates.push(json!({"sessionUpdate": "tool_call_update", "toolCallId": key,
		"status": if failed { "failed" } else { "completed" }, "content": content}));
	Some(updates)
}

/// A tool use ended in a record too long to read: it returned [`CUT`],
/// and an edit carries no diff.
pub fn cut(key: &str, failed: bool, under_way: &UnderWay) -> Vec<Value> {
	let line = json!({"toolCallId": key, "isError": failed,
		"result": {"content": [{"type": "text", "text": CUT}]}});
	finished(&line, under_way).unwrap_or_default()
}

/// The diff of a finished edit of `path`, from the patch Pi made of it:
/// its hunks under the headers of a git patch that names the file absolute,
/// as ACP's `git_patch` does.
fn edited(line: &Value, path: &str) -> Option<Value> {
	let patch = str_at(line, "/result/details/patch")?;
	let hunks = lines::hunks(patch)?;
	let text = format!("{}{hunks}", git_headers(path));
	Some(
		json!({"type": "diff", "changes": [{"operation": "modify", "path": path}],
		"patch": {"format": "git_patch", "text": text}}),
	)
}

/// The one field of a question's form.
pub const FIELD: &str = "answer";

/// Which of an extension's dialogs a question asks, which decides how its
/// answer goes back.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Dialog {
	/// One of a list, answered with the choice.
	Select,
	/// Yes or no, answered as a confirmation.
	Confirm,
	/// Free text, from a line or an editor.
	Text,
}

/// The question an extension's dialog asks, as the form of an elicitation.
pub fn question(line: &Value) -> Option<(Dialog, Value)> {
	let title = str_at(line, "/title")?;
	let (dialog, message, field) = match str_at(line, "/method")? {
		"select" => {
			let options = line.get("options")?.as_array()?;
			(Dialog::Select, title, json!({"type": "string", "enum": options}))
		}
		"confirm" => {
			let choices = json!([{"const": "yes", "title": "Yes"}, {"const": "no", "title": "No"}]);
			let mut field = json!({"type": "string", "oneOf": choices});
			if let Some(message) = str_at(line, "/message") {
				field["description"] = json!(message);
			}
			(Dialog::Confirm, title, field)
		}
		"input" | "editor" => (Dialog::Text, title, json!({"type": "string"})),
		_ => return None,
	};
	let schema = json!({"type": "object", "properties": {FIELD: field}, "required": [FIELD]});
	Some((
		dialog,
		json!({"mode": "form", "message": message, "requestedSchema": schema}),
	))
}

/// The response to a dialog with id `id`, from the client's result: the
/// value given, or a cancellation for anything the person declined.
pub fn response(id: &str, dialog: Dialog, result: Option<&Value>) -> String {
	let given = result
		.filter(|result| str_at(result, "/action") == Some("accept"))
		.and_then(|result| str_at(result, &format!("/content/{FIELD}")));
	let response = match (dialog, given) {
		(_, None) => json!({"type": "extension_ui_response", "id": id, "cancelled": true}),
		(Dialog::Confirm, Some(given)) => {
			json!({"type": "extension_ui_response", "id": id, "confirmed": given == "yes"})
		}
		(Dialog::Select | Dialog::Text, Some(given)) => {
			json!({"type": "extension_ui_response", "id": id, "value": given})
		}
	};
	lines::line(&response)
}

/// The commands Pi offers, from its answer to `get_commands`.
pub fn commands(data: &Value) -> Value {
	let listed = data.get("commands").and_then(Value::as_array).into_iter().flatten();
	let commands: Vec<Value> = listed
		.filter_map(|command| {
			let name = str_at(command, "/name")?;
			let description = str_at(command, "/description").unwrap_or_default();
			Some(json!({"name": name, "description": description}))
		})
		.collect();
	json!({"sessionUpdate": "available_commands_update", "availableCommands": commands})
}

/// How much of the model's context the session uses, from Pi's answer to
/// `get_session_stats`, or none before a model reports it.
pub fn usage(data: &Value) -> Option<Value> {
	let used = data.pointer("/contextUsage/tokens").and_then(Value::as_u64)?;
	let size = data.pointer("/contextUsage/contextWindow").and_then(Value::as_u64)?;
	Some(json!({"sessionUpdate": "usage_update", "used": used, "size": size}))
}

#[cfg(test)]
mod tests;
