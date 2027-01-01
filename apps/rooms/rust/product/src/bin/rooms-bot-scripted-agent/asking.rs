//! The requests `rooms-bot-scripted-agent` makes of the bot, a permission or a
//! form, and the answer it logs to `answers.log` and ends its work with.
use super::{Agent, append, send};
use serde_json::{Value, json};

impl Agent {
	pub(super) fn ask_permission(&mut self, kind: &str, title: &str, path: &str, message_id: &str) {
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

	pub(super) fn ask_question(&mut self, message: &str, properties: Value, message_id: &str) {
		self.asking = true;
		send(
			&json!({"jsonrpc": "2.0", "id": "ask", "method": "elicitation/create", "params": {
				"sessionId": self.session,
				"mode": "form",
				"message": message,
				"_meta": {"rooms.glowcap.dev:userMessageId": message_id},
				"requestedSchema": {"type": "object", "properties": properties},
			}}),
		);
	}

	/// The bot's answer to the request the agent made, which ends the work
	/// that waited on it.
	pub(super) fn answered(&mut self, message: &Value) {
		let result = &message["result"];
		let said = if let Some(outcome) = result.pointer("/outcome/outcome").and_then(Value::as_str) {
			match result.pointer("/outcome/optionId").and_then(Value::as_str) {
				Some(option) => format!("{outcome} {option}"),
				None => outcome.to_owned(),
			}
		} else if let Some(action) = result["action"].as_str() {
			match (
				result.pointer("/content/answer").and_then(Value::as_str),
				result.get("content"),
			) {
				(Some(given), _) => format!("{action} {given}"),
				(None, Some(content)) => format!("{action} {content}"),
				(None, None) => action.to_owned(),
			}
		} else {
			format!("error {}", message["error"]["code"])
		};
		append(&self.dir.join("answers.log"), &said);
		if std::mem::take(&mut self.asking) {
			self.answer(&said);
		}
	}
}
