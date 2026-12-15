//! The requests an ACP adapter makes of the bot. The ceiling answers a permission request at once or
//! leaves it open, and a form the bot can show is held and asked one
//! question at a time, as [`form`] reads it.
//! A held request waits for [`Asked::answer`], for the turn to be cancelled,
//! or for the adapter to withdraw it, and each of those settles it once.
pub(crate) mod form;

use super::{
	answer_delivery,
	ceiling::{Ceiling, Verdict},
	rpc,
};
use crate::bot::harness::{Act, Ask, Asking, Exchanged, Signal, Step};
use rooms_application::live::transcript::{Answer, MAX_BODY_BYTES, MAX_ENTRIES, Request};
use serde_json::{Value, json};
use std::collections::BTreeMap;

pub(super) struct Asked {
	ceiling: Ceiling,
	/// The requests waiting for an answer, by the request id as the adapter
	/// wrote it, so a repeated id is found while its request waits.
	held: BTreeMap<String, Held>,
	/// The number the next held request takes as its key.
	next: u64,
}

struct Held {
	id: Value,
	/// The key the bot shows for the request and takes back with its answer.
	/// The adapter may reuse an id once its request is answered or withdrawn,
	/// so the key is minted here and never repeats, and a late answer to an
	/// earlier request settles nothing.
	key: String,
	form: Form,
}

/// How an answer becomes the adapter's result.
enum Form {
	/// A permission request, with the option id of each choice it shows and
	/// the outcome that declines it.
	Permission { options: Vec<String>, decline: Value },
	/// A form, asked one question at a time.
	Question(form::Form),
}

impl Form {
	/// The ACP method of the request this answers.
	fn method(&self) -> &'static str {
		match self {
			Self::Permission { .. } => "session/request_permission",
			Self::Question(_) => "elicitation/create",
		}
	}

	/// The adapter's request `id`, every field name, option identifier, and
	/// gathered answer share one budget with the key used by the runner.
	/// Count the request ID both as the lookup key `adapter_id` and in its
	/// original form for the reply.
	fn fits(&self, key: &str, adapter_id: &str, id: &Value) -> bool {
		let kept = match self {
			Self::Permission { options, .. } => options.iter().map(String::len).sum(),
			Self::Question(form) => form.bytes(),
		};
		let id_bytes = adapter_id.len() + id.as_str().map_or(0, str::len);
		id_bytes + key.len() + kept <= MAX_BODY_BYTES
	}

	fn decline(self) -> Value {
		match self {
			Self::Permission { decline, .. } => json!({"outcome": decline}),
			Self::Question(_) => json!({"action": "decline"}),
		}
	}
}

impl Asked {
	pub(super) fn new(ceiling: Ceiling) -> Self {
		Self {
			ceiling,
			held: BTreeMap::new(),
			next: 0,
		}
	}

	/// Answer the adapter's request at once, or hold it and ask.
	pub(super) fn request(&mut self, id: &Value, method: &str, params: &Value, out: &mut Exchanged) {
		if !(id.is_string() || id.is_i64()) {
			out.lines.push(rpc::error(
				&Value::Null,
				rpc::INVALID_REQUEST,
				"a request id must be a string or an integer",
			));
			return;
		}
		let adapter_id = id.to_string();
		if self.held.contains_key(&adapter_id) {
			out.lines.push(rpc::error(
				id,
				rpc::INVALID_REQUEST,
				"a request with this id is already waiting",
			));
			return;
		}
		let (ask, form) = match method {
			"session/request_permission" => match self.ceiling.verdict(params) {
				Verdict::Decided(outcome) => {
					out.lines.push(rpc::result(id, json!({"outcome": outcome})));
					return;
				}
				Verdict::Open {
					prompt,
					choices,
					decline,
				} => {
					let (names, options) = choices.into_iter().unzip();
					let ask = asking(Asking::Approval, prompt, names, false);
					let Some(ask) = ask else {
						out.lines.push(rpc::result(id, json!({"outcome": decline})));
						return;
					};
					(ask, Form::Permission { options, decline })
				}
			},
			"elicitation/create" => match form::Form::read(params) {
				Some((ask, form)) => (ask, Form::Question(form)),
				None => {
					out.lines.push(rpc::result(id, json!({"action": "decline"})));
					return;
				}
			},
			_ => {
				let detail = format!("the bot does not offer {method}");
				out.lines.push(rpc::error(id, rpc::METHOD_NOT_FOUND, &detail));
				return;
			}
		};
		// Each waiting request needs its own transcript entry. An excess request
		// gets its ordinary refusal without displacing an existing reader's answer.
		if self.held.len() >= MAX_ENTRIES || !form.fits(&self.next.to_string(), &adapter_id, id) {
			out.lines.push(rpc::result(id, form.decline()));
			return;
		}
		let key = self.mint();
		self.held.insert(
			adapter_id,
			Held {
				id: id.clone(),
				key: key.clone(),
				form,
			},
		);
		out.signals.push(Signal::Step(Step::of(Act::Ask { key, ask })));
	}

	/// The key the next held question takes, which no earlier one took.
	fn mint(&mut self) -> String {
		let key = self.next.to_string();
		self.next += 1;
		key
	}

	/// Settle the request `key` names with `answer`, or decline it with none.
	/// A request that already settled takes nothing. An answer the request
	/// does not offer declines it.
	pub(super) fn answer(&mut self, key: &str, answer: Option<Answer>) -> Exchanged {
		self.reported_answer(key, answer, None)
	}

	/// Settle the request `key` names as [`Asked::answer`] does, with the
	/// adapter's result marked with `receipt`. An answer that leaves a form's
	/// next question to ask settles `key`, asks that question under a new
	/// key, and writes nothing, so `receipt` marks nothing. A form that would
	/// then hold more than its budget is declined.
	pub(super) fn reported_answer(&mut self, key: &str, answer: Option<Answer>, receipt: Option<u64>) -> Exchanged {
		let mut out = Exchanged::default();
		let Some(adapter_id) = self
			.held
			.iter()
			.find(|(_, held)| held.key == key)
			.map(|(id, _)| id.clone())
		else {
			return out;
		};
		let Some(Held { id, form, .. }) = self.held.remove(&adapter_id) else {
			return out;
		};
		let (mut result, answer) = match (form, answer) {
			(Form::Permission { options, decline }, answer) => {
				match answer
					.as_ref()
					.and_then(|answer| options.get(usize::from(answer.choice?)))
				{
					Some(option) => (json!({"outcome": {"outcome": "selected", "optionId": option}}), answer),
					None => (json!({"outcome": decline}), None),
				}
			}
			(Form::Question(mut form), Some(answer)) => match form.answer(&answer) {
				form::Next::Asks(ask) => {
					let form = Form::Question(form);
					if form.fits(&self.next.to_string(), &adapter_id, &id) {
						let next = self.mint();
						out.signals.push(settled(key.to_owned(), Some(answer)));
						out.signals
							.push(Signal::Step(Step::of(Act::Ask { key: next.clone(), ask })));
						self.held.insert(adapter_id, Held { id, key: next, form });
						return out;
					}
					(form.decline(), None)
				}
				form::Next::Accepted(content) => (json!({"action": "accept", "content": content}), Some(answer)),
				form::Next::Declined => (json!({"action": "decline"}), None),
			},
			(Form::Question(_), None) => (json!({"action": "decline"}), None),
		};
		if let Some(receipt) = receipt {
			answer_delivery::mark(&mut result, receipt);
		}
		out.lines.push(rpc::result(&id, result));
		out.signals.push(settled(key.to_owned(), answer));
		out
	}

	/// Cancel every held request, as the turn's cancellation asks: ACP has
	/// the client answer each waiting permission request `cancelled`.
	pub(super) fn cancel(&mut self) -> Exchanged {
		let mut out = Exchanged::default();
		for held in std::mem::take(&mut self.held).into_values() {
			out.lines
				.push(rpc::cancelled(&held.id, held.form.method(), "the turn was cancelled"));
			out.signals.push(settled(held.key, None));
		}
		out
	}

	/// The adapter withdrew a request with `$/cancel_request`. The bot still
	/// answers it, as a cancelled request of its method.
	pub(super) fn withdrawn(&mut self, params: &Value, out: &mut Exchanged) {
		let Some(id) = params.get("requestId") else {
			return;
		};
		if let Some(held) = self.held.remove(&id.to_string()) {
			out.lines.push(rpc::cancelled(
				&held.id,
				held.form.method(),
				"the agent withdrew the request",
			));
			out.signals.push(settled(held.key, None));
		}
	}
}

fn settled(key: String, answer: Option<Answer>) -> Signal {
	Signal::Step(Step::of(Act::Settled { key, answer }))
}

/// What a request shows, when the transcript can hold it as one request
/// entry: a prompt, at most its bound of choices, each one plain line.
pub(super) fn asking(asking: Asking, prompt: String, choices: Vec<String>, free_text: bool) -> Option<Ask> {
	let request = Request {
		prompt,
		choices,
		free_text,
		answer: None,
		control: None,
	};
	request.check().ok()?;
	Some(Ask {
		asking,
		prompt: request.prompt,
		choices: request.choices,
		free_text,
	})
}

#[cfg(test)]
mod tests;
