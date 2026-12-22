//! What one run asks of its adapter, and how the client reads it apart from
//! its session's stages: how a line reaches the client, how an error or a
//! stop reason ends the run, and which setting holds the model.
use super::{
	handshake,
	rpc::{self, Message, Refusal},
	v2::Client,
};
use crate::bot::harness::{Act, Exchanged, FailureKind, Permission, Signal, Skipped, Step, Thread, lines};
use serde_json::{Value, json};

/// What a run asks of its adapter, from the turn.
pub struct Setup {
	pub rooms: Option<super::super::mcp::Server>,
	/// The turn's environment, which the Rooms server registration repeats
	/// because an adapter need not pass its own to the servers it starts.
	pub environment: Vec<(std::ffi::OsString, std::ffi::OsString)>,
	/// The working directory, as an absolute path.
	pub cwd: String,
	/// The session to continue, with the settings a member chose in it.
	pub resume: Option<crate::bot::harness::Resume>,
	/// What the bot adds to the agent's own instructions.
	pub system: String,
	/// The model the agent runs, by the adapter's name for it.
	pub model: Option<String>,
	pub effort: Option<String>,
	/// The operator's ceiling over what the agent does without asking.
	pub permission: Permission,
	/// The built-in adapter can negotiate a receipt beyond its own input pipe.
	pub answer_receipts: bool,
	/// Whether the run is a scheduled check-in, whose system prompt replaces
	/// the agent's own and which is given no Rooms tools.
	pub check_in: bool,
}

impl Setup {
	/// What every request that opens a session carries, or why the adapter
	/// cannot open one for this run: the bot gives every turn a system prompt,
	/// which an adapter that offers none would drop, a check-in's replaces
	/// the agent's own, and the Rooms tools need the turn's paths, which ACP
	/// carries only as text. The Rooms server goes to an adapter that offers
	/// stdio servers, for a full run that is no check-in.
	pub(super) fn opening(&self, offers: handshake::Offers) -> Result<Value, (FailureKind, String)> {
		let mut params = json!({"cwd": self.cwd, "mcpServers": []});
		if offers.stdio
			&& !self.check_in
			&& self.permission == Permission::Full
			&& let Some(rooms) = &self.rooms
		{
			let server = rooms.acp(&self.environment).map_err(|name| {
				(
					FailureKind::Declined,
					format!("{name} is not UTF-8, so the Rooms tools cannot reach this turn through ACP"),
				)
			})?;
			params["mcpServers"] = json!([server]);
		}
		if self.system.is_empty() {
			return Ok(params);
		}
		if !offers.system_prompt {
			return Err((FailureKind::Declined, handshake::NO_SYSTEM_PROMPT.into()));
		}
		if self.check_in && !offers.system_override {
			return Err((FailureKind::Declined, handshake::NO_SYSTEM_OVERRIDE.into()));
		}
		params["systemPrompt"] = handshake::system_prompt(&self.system, self.check_in);
		Ok(params)
	}

	/// The id that opened. A successful resume may omit the id.
	pub(super) fn session_id(&self, opened: &Value) -> Option<String> {
		lines::str_at(opened, "/sessionId")
			.map(str::to_owned)
			.or_else(|| self.resume.as_ref().map(|resume| resume.id.clone()))
	}

	/// A generic resume refusal leaves the stored session available for retry.
	pub(super) fn not_opened(&self, refusal: Refusal, out: &mut Exchanged) -> (FailureKind, String) {
		match &self.resume {
			Some(resume) => {
				out.signals.push(Signal::Session(resume.id.clone()));
				(refusal_kind(&refusal), refusal.message)
			}
			None => (refusal_kind(&refusal), refusal.message),
		}
	}
}

/// The ids of a run's requests, from 0.
#[derive(Default)]
pub(super) struct Requests(u64);

impl Requests {
	/// A request line and the id its answer will name.
	pub(super) fn line(&mut self, method: &str, params: Value) -> (u64, String) {
		let id = self.0;
		self.0 += 1;
		(id, rpc::request(id, method, params))
	}
}

/// Whether a failure of `kind` ends the thread. A crash may be the process's
/// fault, and a turn tried again runs a new process. Any other failure is the
/// turn's alone.
pub(super) fn ends_thread(kind: FailureKind) -> bool {
	matches!(kind, FailureKind::Crash)
}

/// How an error response fails the run. A missing sign-in has a code of its
/// own, whatever class the error names. Otherwise the class the error
/// classification proposal gives decides: a limit the agent's account or
/// provider set, an outage of the service behind it, or a request that a
/// second try would send again, which the run declines. The bot's own
/// adapter names one more class, an agent that is not listening. An error that
/// names no class fails by its code: a quota the account used up is a usage
/// limit, and params or a protocol version the adapter refuses decline.
/// Every other error is a crash the turn may try again.
pub(crate) fn refusal_kind(refusal: &Refusal) -> FailureKind {
	if refusal.code == rpc::AUTH_REQUIRED {
		return FailureKind::SignIn;
	}
	match refusal.kind.as_deref() {
		// A rate limit and a used-up allowance both ask the person to wait, and
		// `retryable` alone never permits an automatic retry (error
		// classification proposal, Client rules).
		Some("usage_limit" | "rate_limited" | "budget_exceeded") => return FailureKind::UsageLimit,
		Some("overloaded" | "connection" | "provider_error") => return FailureKind::Outage,
		Some("invalid_request" | "policy" | "context_window_exceeded") => return FailureKind::Declined,
		Some(rpc::UNATTENDED) => return FailureKind::Unattended,
		_ => {}
	}
	match refusal.code {
		rpc::QUOTA_EXCEEDED => FailureKind::UsageLimit,
		rpc::INVALID_PARAMS | rpc::UNSUPPORTED_VERSION => FailureKind::Declined,
		_ => FailureKind::Crash,
	}
}

/// The refusal a model provider's HTTP `status` means, with `message` as its
/// words, or none for a status with no fixed meaning. Pi reads a 401 and a
/// 403 as a sign-in.
pub(crate) fn provider_refusal(status: u64, message: &str) -> Option<Refusal> {
	if matches!(status, 401 | 403) {
		return Some(Refusal::new(rpc::AUTH_REQUIRED, message));
	}
	let kind = status_kind(status)?;
	Some(Refusal::new(rpc::INTERNAL_ERROR, message).of_kind(kind))
}

/// The class a model provider's HTTP `status` names whatever the agent: a
/// rate limit, an overload, or another failure of the provider's own.
pub(crate) fn status_kind(status: u64) -> Option<&'static str> {
	Some(match status {
		429 => "rate_limited",
		503 | 529 => "overloaded",
		500..=599 => "provider_error",
		_ => return None,
	})
}

/// How a refused model choice fails the run: the session cannot run the
/// model the operator chose, unless a sign-in is missing.
pub(super) fn not_chosen(refusal: Refusal) -> (FailureKind, String) {
	let kind = match refusal.code {
		rpc::AUTH_REQUIRED => FailureKind::SignIn,
		_ => FailureKind::Declined,
	};
	(kind, refusal.message)
}

/// Why the agent's work stopped without an answer, or none when it ended its
/// turn. Only `end_turn` ends it with an answer.
pub(super) fn stopped(reason: &str) -> Option<(FailureKind, String)> {
	let (kind, detail) = match reason {
		"end_turn" => return None,
		"refusal" => (FailureKind::Declined, "the agent refused the request"),
		"max_tokens" => (FailureKind::Declined, "the agent reached its token limit"),
		"max_turn_requests" => (
			FailureKind::Declined,
			"the agent reached its limit of model requests in one turn",
		),
		// The bot cancelled the turn, or the agent stopped itself, as it does
		// when the bot refuses what it asked.
		"cancelled" => (FailureKind::Declined, "the turn was cancelled"),
		other => {
			return Some((FailureKind::Crash, format!("the turn ended with stop reason {other}")));
		}
	};
	Some((kind, detail.to_owned()))
}

/// Use the standardized category. Each adapter picks its own config id.
pub(super) fn selection<'a>(
	options: &'a Value,
	category: &str,
	name: &str,
	value: &Value,
) -> Result<Option<&'a str>, String> {
	let options = options.as_array().map(Vec::as_slice).unwrap_or_default();
	let mut offered = options.iter().filter(|option| {
		lines::str_at(option, "/category") == Some(category) && lines::str_at(option, "/type") == Some("select")
	});
	let setting = offered
		.next()
		.ok_or_else(|| format!("the adapter offers no {name} setting"))?;
	if offered.next().is_some() {
		return Err(format!("the adapter offers multiple {name} settings"));
	}
	match needs_change(setting, value) {
		None => Err(format!(
			"the adapter offers no {name} named {}",
			value.as_str().unwrap_or_default()
		)),
		Some(false) => Ok(None),
		Some(true) => {
			let id = lines::str_at(setting, "/configId")
				.filter(|id| !id.is_empty())
				.ok_or_else(|| format!("the adapter's {name} setting has no id"))?;
			if options
				.iter()
				.filter(|other| lines::str_at(other, "/configId") == Some(id))
				.nth(1)
				.is_some()
			{
				return Err(format!("the adapter reused the {name} setting id"));
			}
			Ok(Some(id))
		}
	}
}

/// Whether `setting`, one of a session's `configOptions`, must change to
/// hold `value`: not when it holds it already, and none when it offers no
/// such value. A choice is one of the setting's values, which may stand in
/// groups, and a toggle takes either state.
pub(super) fn needs_change(setting: &Value, value: &Value) -> Option<bool> {
	if setting.get("currentValue") == Some(value) {
		return Some(false);
	}
	let offered = match lines::str_at(setting, "/type")? {
		"select" => value.is_string() && choices(setting).any(|choice| choice.get("value") == Some(value)),
		"boolean" => value.is_boolean(),
		_ => false,
	};
	offered.then_some(true)
}

/// Every value `setting` offers, out of the groups they may stand in.
pub(super) fn choices(setting: &Value) -> impl Iterator<Item = &Value> {
	let values = setting.get("options").and_then(Value::as_array).into_iter().flatten();
	values.flat_map(|value| match value.get("options").and_then(Value::as_array) {
		Some(grouped) => grouped.iter().collect(),
		None => vec![value],
	})
}

/// A running conversation can receive requests from itself and its announced
/// children. In a shared session, the root also has to identify the work that
/// is asking. Only the root's permission subject updates a root tool call.
fn request(client: &mut Client, id: &Value, method: &str, params: &Value, out: &mut Exchanged) {
	if matches!(method, "session/request_permission" | "elicitation/create") {
		let session = lines::str_at(params, "/sessionId");
		let subject = super::ceiling::tool_subject(params);
		let tool = if method == "session/request_permission" {
			subject.and_then(|tool| lines::str_at(tool, "/toolCallId"))
		} else {
			lines::str_at(params, "/toolCallId")
		};
		let root = session.is_some() && session == client.session();
		if !client.request_belongs_to_audience(session, params, tool, out) {
			out.lines
				.push(rpc::cancelled(id, method, "the request belongs to no audience"));
			return;
		}
		if method == "session/request_permission"
			&& root
			&& let Some(tool) = subject
			&& !client.permission_tool(tool, out)
		{
			out.lines.push(rpc::cancelled(id, method, "the bot refuses the tool"));
			return;
		}
	}
	client.asked().request(id, method, params, out);
}

/// What the client does with one line of the adapter's, which it parsed as
/// `parsed`. A request the adapter makes is answered or held by its asked
/// requests, and a notification the protocol defines no use of for the
/// client is kept as the adapter wrote it.
pub(super) fn read(client: &mut Client, line: &str, parsed: Option<Value>) -> Exchanged {
	let mut out = Exchanged::default();
	match parsed.and_then(rpc::message) {
		Some(Message::Response { id, outcome }) => client.respond(id, outcome, &mut out),
		Some(Message::Request { id, method, params }) => request(client, &id, &method, &params, &mut out),
		// The request it could not read is one the run still waits on.
		Some(Message::Unread(refusal)) if !client.settled() => {
			client.fail(FailureKind::Crash, rpc::unread(&refusal), &mut out);
		}
		Some(Message::Unread(_)) => {}
		Some(Message::Notification { method, params }) if method == "session/update" => {
			client.updated(&params, &mut out);
		}
		Some(Message::Notification { method, params }) if method == "$/cancel_request" => {
			client.asked().withdrawn(&params, &mut out);
		}
		Some(Message::Notification { method, .. }) if !client.shared_audiences() => {
			out.signals.push(Signal::Step(Step::of(Act::Raw {
				name: method,
				line: line.to_owned(),
			})))
		}
		Some(Message::Notification { .. }) => {}
		None => out.lines.extend(rpc::unreadable(line)),
	}
	settle_held(client, &mut out);
	out
}

/// A request still held once the run has no prompt under way waits for a
/// turn that is over, so it is cancelled as Stop would.
fn settle_held(client: &mut Client, out: &mut Exchanged) {
	if client.settled() {
		let cancelled = client.asked().cancel();
		out.lines.extend(cancelled.lines);
		out.signals.extend(cancelled.signals);
	}
}

/// What the client does with a line of the adapter's too long to read. A
/// request is refused by its id, and an answer to the bot's request fails
/// that request. Anything else is lost, and the run's end notes it.
pub(super) fn skipped(client: &mut Client, skipped: &Skipped) -> Exchanged {
	let mut out = Exchanged::default();
	match (skipped.member("id"), skipped.member("method")) {
		(Some(id), Some(_)) => {
			if let Ok(id) = serde_json::from_str::<Value>(id) {
				out.lines
					.push(rpc::error(&id, rpc::INVALID_REQUEST, rpc::TOO_LONG_REQUEST));
			}
		}
		(Some(id), None) => {
			if let Ok(id) = id.parse::<u64>() {
				client.respond(
					id,
					Err(Refusal::new(rpc::INTERNAL_ERROR, rpc::TOO_LONG_ANSWER)),
					&mut out,
				);
			}
		}
		(None, _) => {}
	}
	settle_held(client, &mut out);
	out
}

#[cfg(test)]
pub(super) mod testing;
