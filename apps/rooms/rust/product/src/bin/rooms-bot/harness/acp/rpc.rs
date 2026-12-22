//! JSON-RPC 2.0 as ACP frames it: one message per line. The bot numbers its
//! own requests, so a response it reads carries one of those numbers, and a
//! request the adapter makes keeps the id the adapter gave it.
use crate::bot::harness::lines::line;
use serde_json::{Value, json};

/// The line is not JSON.
pub const PARSE_ERROR: i64 = -32700;
/// The adapter does not offer the method.
pub const METHOD_NOT_FOUND: i64 = -32601;
/// The adapter refused a request's params as they were sent.
pub const INVALID_PARAMS: i64 = -32602;
/// The adapter needs a sign-in before it can do what was asked.
pub const AUTH_REQUIRED: i64 = -32000;
/// The session or other resource a request names does not exist.
pub const RESOURCE_NOT_FOUND: i64 = -32002;
/// The agent's account reached a limit of its plan, credit, or spending.
pub const QUOTA_EXCEEDED: i64 = -32003;
/// The request is not one the receiver can take now.
pub const INVALID_REQUEST: i64 = -32600;
/// The receiver failed while handling the request.
pub const INTERNAL_ERROR: i64 = -32603;
/// The adapter speaks no protocol version at or below the one asked for.
/// Version 2 names it.
pub const UNSUPPORTED_VERSION: i64 = -32022;
/// Its sender withdrew the request before it was done, from the range LSP
/// reserves, which ACP's error codes name.
pub const REQUEST_CANCELLED: i64 = -32800;

/// The class of a refusal from an agent that runs elsewhere and is not
/// listening. The bot's own adapter sends it, and no outside agent does.
pub const UNATTENDED: &str = "unattended";

/// Why a request too long to read is refused by its id, with
/// [`INVALID_REQUEST`]: the bot's client and its own adapter refuse one alike.
pub const TOO_LONG_REQUEST: &str = "the request is longer than the bot reads";

/// Why a request fails when its answer is too long to read: the bot's
/// client and its own adapter fail one alike.
pub const TOO_LONG_ANSWER: &str = "the adapter's answer is longer than the bot reads";

/// Why the work fails when the adapter answers with an error it ties to no
/// request, because it could not read a line the bot sent.
pub fn unread(refusal: &Refusal) -> String {
	format!("the adapter could not read what the bot sent: {}", refusal.message)
}

/// One line the adapter wrote.
#[derive(Debug, PartialEq)]
pub enum Message {
	/// The answer to the bot's request `id`.
	Response { id: u64, outcome: Result<Value, Refusal> },
	/// The adapter asks the bot something, and waits for the answer to `id`.
	Request { id: Value, method: String, params: Value },
	/// The adapter tells the bot something and waits for nothing.
	Notification { method: String, params: Value },
	/// An error the adapter ties to no request, because it could not read the
	/// one it answers.
	Unread(Refusal),
}

/// An error response. `kind` is the error's class, which the error
/// classification proposal carries in the error's `data` and leaves out
/// when the sender does not know it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Refusal {
	pub code: i64,
	pub message: String,
	pub kind: Option<String>,
}

impl Refusal {
	/// A refusal of `code` with no class.
	pub fn new(code: i64, message: impl Into<String>) -> Self {
		Self {
			code,
			message: message.into(),
			kind: None,
		}
	}

	/// The same refusal, of class `kind`.
	pub fn of_kind(self, kind: &str) -> Self {
		Self {
			kind: Some(kind.to_owned()),
			..self
		}
	}

	/// The error object that carries it.
	pub fn error(&self) -> Value {
		let mut error = json!({"code": self.code, "message": self.message});
		if let Some(kind) = &self.kind {
			error["data"] = json!({"kind": kind});
		}
		error
	}
}

/// The message a line holds. A line that is not a JSON-RPC message, and a
/// response to an id the bot never used, hold none.
pub fn parse(line: &str) -> Option<Message> {
	message(serde_json::from_str(line).ok()?)
}

/// The message a line already parsed as `value` holds, as [`parse`] reads it.
pub fn message(value: Value) -> Option<Message> {
	let Value::Object(mut message) = value else {
		return None;
	};
	let params = message.remove("params").unwrap_or(Value::Null);
	match (message.remove("method"), message.remove("id")) {
		(Some(Value::String(method)), Some(id)) => Some(Message::Request { id, method, params }),
		(Some(Value::String(method)), None) => Some(Message::Notification { method, params }),
		(None, Some(Value::Null)) => message.remove("error").map(|error| Message::Unread(refusal(&error))),
		(None, Some(id)) => {
			let id = id.as_u64()?;
			let outcome = match (message.remove("result"), message.remove("error")) {
				(_, Some(error)) => Err(refusal(&error)),
				(result, None) => Ok(result.unwrap_or(Value::Null)),
			};
			Some(Message::Response { id, outcome })
		}
		_ => None,
	}
}

/// The refusal an error object carries.
pub fn refusal(error: &Value) -> Refusal {
	Refusal {
		code: error.get("code").and_then(Value::as_i64).unwrap_or_default(),
		message: error
			.get("message")
			.and_then(Value::as_str)
			.unwrap_or_default()
			.to_owned(),
		kind: error.pointer("/data/kind").and_then(Value::as_str).map(str::to_owned),
	}
}

/// What the line that [`parse`] read no message from is answered with, or
/// none for a response, which is never answered. A line that is not JSON is a
/// parse error, and any other line that is no request or notification is an
/// invalid request, which names the line's id when it holds a readable one.
pub fn unreadable(line: &str) -> Option<String> {
	let Ok(message) = serde_json::from_str::<Value>(line) else {
		return Some(error(&Value::Null, PARSE_ERROR, "the line is not JSON"));
	};
	let id = match message.as_object() {
		Some(object) if object.contains_key("result") || object.contains_key("error") => return None,
		Some(object) => object
			.get("id")
			.filter(|id| id.is_string() || id.is_i64() || id.is_u64())
			.cloned()
			.unwrap_or(Value::Null),
		None => Value::Null,
	};
	Some(error(&id, INVALID_REQUEST, "the line is not a JSON-RPC message"))
}

/// The bot's request `id`.
pub fn request(id: u64, method: &str, params: Value) -> String {
	line(&json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params}))
}

/// The bot's notification `method`, which the adapter does not answer.
pub fn notification(method: &str, params: Value) -> String {
	line(&json!({"jsonrpc": "2.0", "method": method, "params": params}))
}

/// The bot's answer to the adapter's request `id`.
pub fn result(id: &Value, result: Value) -> String {
	line(&json!({"jsonrpc": "2.0", "id": id, "result": result}))
}

/// The bot's answer to the adapter's request `id` of `method` that nobody
/// will answer, because the work it belongs to was cancelled or a side
/// withdrew it. ACP has a client answer a permission request with the
/// `cancelled` outcome and a form with the `cancel` action, and any other
/// request hears the code for a cancelled request with `detail`.
pub fn cancelled(id: &Value, method: &str, detail: &str) -> String {
	match method {
		"session/request_permission" => result(id, json!({"outcome": {"outcome": "cancelled"}})),
		"elicitation/create" => result(id, json!({"action": "cancel"})),
		_ => error(id, REQUEST_CANCELLED, detail),
	}
}

/// The bot's refusal of the adapter's request `id`.
pub fn error(id: &Value, code: i64, message: &str) -> String {
	refused(id, &Refusal::new(code, message))
}

/// The error answering request `id` with `refusal`.
pub fn refused(id: &Value, refusal: &Refusal) -> String {
	line(&json!({"jsonrpc": "2.0", "id": id, "error": refusal.error()}))
}

#[cfg(test)]
mod tests {
	use super::*;

	#[test]
	fn a_line_is_a_response_a_request_or_a_notification() {
		assert_eq!(
			parse(r#"{"jsonrpc":"2.0","id":3,"result":{"a":1}}"#),
			Some(Message::Response {
				id: 3,
				outcome: Ok(json!({"a": 1}))
			})
		);
		assert_eq!(
			parse(r#"{"jsonrpc":"2.0","id":3,"error":{"code":-32000,"message":"sign in"}}"#),
			Some(Message::Response {
				id: 3,
				outcome: Err(Refusal {
					code: AUTH_REQUIRED,
					message: "sign in".into(),
					kind: None
				})
			})
		);
		assert_eq!(
			parse(r#"{"jsonrpc":"2.0","id":"x","method":"fs/read_text_file","params":{}}"#),
			Some(Message::Request {
				id: json!("x"),
				method: "fs/read_text_file".into(),
				params: json!({})
			})
		);
		assert_eq!(
			parse(r#"{"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"bad json"}}"#),
			Some(Message::Unread(Refusal {
				code: -32700,
				message: "bad json".into(),
				kind: None
			}))
		);
		assert_eq!(
			parse(r#"{"jsonrpc":"2.0","method":"session/update","params":{"b":2}}"#),
			Some(Message::Notification {
				method: "session/update".into(),
				params: json!({"b": 2})
			})
		);
	}

	#[test]
	fn a_response_to_an_id_the_bot_never_used_and_a_stray_line_hold_nothing() {
		assert_eq!(parse(r#"{"jsonrpc":"2.0","id":"x","result":null}"#), None);
		assert_eq!(parse(r#"{"jsonrpc":"2.0","id":null,"result":null}"#), None);
		assert_eq!(parse("Loading..."), None);
		assert_eq!(parse("[1]"), None);
	}

	#[test]
	fn a_line_that_is_no_message_is_answered_by_what_is_wrong_with_it_and_a_response_never_is() {
		let answered = |line: &str| {
			unreadable(line).map(|answer| {
				let answer: Value = serde_json::from_str(&answer).unwrap();
				(answer["error"]["code"].as_i64().unwrap(), answer["id"].clone())
			})
		};
		assert_eq!(answered("{"), Some((PARSE_ERROR, Value::Null)));
		assert_eq!(answered("not json"), Some((PARSE_ERROR, Value::Null)));
		assert_eq!(answered("[]"), Some((INVALID_REQUEST, Value::Null)));
		assert_eq!(answered("3"), Some((INVALID_REQUEST, Value::Null)));
		assert_eq!(answered(r#"{"id":"a"}"#), Some((INVALID_REQUEST, json!("a"))));
		assert_eq!(answered(r#"{"id":4,"method":7}"#), Some((INVALID_REQUEST, json!(4))));
		assert_eq!(answered(r#"{"id":{"a":1}}"#), Some((INVALID_REQUEST, Value::Null)));
		assert_eq!(answered(r#"{"id":3,"result":1}"#), None);
		assert_eq!(answered(r#"{"id":"x","error":{"code":1,"message":"m"}}"#), None);
	}

	#[test]
	fn a_request_and_its_answers_are_whole_lines() {
		assert_eq!(
			request(0, "initialize", json!({})),
			"{\"id\":0,\"jsonrpc\":\"2.0\",\"method\":\"initialize\",\"params\":{}}\n"
		);
		assert_eq!(
			result(&json!(7), json!(null)),
			"{\"id\":7,\"jsonrpc\":\"2.0\",\"result\":null}\n"
		);
		assert_eq!(
			error(&json!("q"), METHOD_NOT_FOUND, "no"),
			"{\"error\":{\"code\":-32601,\"message\":\"no\"},\"id\":\"q\",\"jsonrpc\":\"2.0\"}\n"
		);
	}
}
