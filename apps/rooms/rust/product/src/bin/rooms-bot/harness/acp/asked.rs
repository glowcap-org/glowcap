//! The requests an ACP adapter makes of the bot. The ceiling answers a permission request at once or
//! leaves it open, and a question asked in a form the bot can show is held.
//! A held request waits for [`Asked::answer`], for the turn to be cancelled,
//! or for the adapter to withdraw it, and each of those settles it once.
use super::{
	answer_delivery,
	ceiling::{Ceiling, Verdict},
	rpc,
};
use crate::bot::harness::{Act, Ask, Asking, Exchanged, Signal, Step, lines};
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
	/// A question with one field, which takes one of `values` or, when there
	/// are none, what the person writes.
	Question { field: String, values: Vec<String> },
}

impl Form {
	/// The adapter's request, field and option identifiers share one budget
	/// with the key used by the runner. Count the request ID both as a lookup
	/// key and in its original form for the reply.
	fn fits(&self, key: &str, id_bytes: usize) -> bool {
		let (field, values) = match self {
			Self::Permission { options, .. } => ("", options),
			Self::Question { field, values } => (field.as_str(), values),
		};
		id_bytes + key.len() + field.len() + values.iter().map(String::len).sum::<usize>() <= MAX_BODY_BYTES
	}

	fn decline(self) -> Value {
		match self {
			Self::Permission { decline, .. } => json!({"outcome": decline}),
			Self::Question { .. } => json!({"action": "decline"}),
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
			"elicitation/create" => match question(params) {
				Some(held) => held,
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
		let key = self.next.to_string();
		let id_bytes = adapter_id.len() + id.as_str().map_or(0, str::len);
		if self.held.len() >= MAX_ENTRIES || !form.fits(&key, id_bytes) {
			out.lines.push(rpc::result(id, form.decline()));
			return;
		}
		self.next += 1;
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

	/// Settle the request `key` names with `answer`, or decline it with none.
	/// A request that already settled takes nothing. An answer the request
	/// does not offer declines it.
	pub(super) fn answer(&mut self, key: &str, answer: Option<Answer>) -> Exchanged {
		self.reported_answer(key, answer, None)
	}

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
		let Some(held) = self.held.remove(&adapter_id) else {
			return out;
		};
		let (mut result, answer) = match (held.form, answer) {
			(Form::Permission { options, decline }, answer) => {
				match answer
					.as_ref()
					.and_then(|answer| options.get(usize::from(answer.choice?)))
				{
					Some(option) => (json!({"outcome": {"outcome": "selected", "optionId": option}}), answer),
					None => (json!({"outcome": decline}), None),
				}
			}
			(Form::Question { field, values }, Some(answer)) => {
				let value = match answer.choice {
					Some(choice) => values.get(usize::from(choice)).cloned(),
					None if values.is_empty() && !answer.text.is_empty() => Some(answer.text.clone()),
					None => None,
				};
				match value {
					Some(value) => (json!({"action": "accept", "content": {field: value}}), Some(answer)),
					None => (json!({"action": "decline"}), None),
				}
			}
			(Form::Question { .. }, None) => (json!({"action": "decline"}), None),
		};
		if let Some(receipt) = receipt {
			answer_delivery::mark(&mut result, receipt);
		}
		out.lines.push(rpc::result(&held.id, result));
		out.signals.push(settled(key.to_owned(), answer));
		out
	}

	/// Cancel every held request, as the turn's cancellation asks: ACP has
	/// the client answer each waiting permission request `cancelled`.
	pub(super) fn cancel(&mut self) -> Exchanged {
		let mut out = Exchanged::default();
		for held in std::mem::take(&mut self.held).into_values() {
			let result = match held.form {
				Form::Permission { .. } => json!({"outcome": {"outcome": "cancelled"}}),
				Form::Question { .. } => json!({"action": "cancel"}),
			};
			out.lines.push(rpc::result(&held.id, result));
			out.signals.push(settled(held.key, None));
		}
		out
	}

	/// The adapter withdrew a request with `$/cancel_request`. The bot still
	/// answers it, with the code for a cancelled request.
	pub(super) fn withdrawn(&mut self, params: &Value, out: &mut Exchanged) {
		let Some(id) = params.get("requestId") else {
			return;
		};
		if let Some(held) = self.held.remove(&id.to_string()) {
			out.lines.push(rpc::error(
				&held.id,
				rpc::REQUEST_CANCELLED,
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
fn asking(asking: Asking, prompt: String, choices: Vec<String>, free_text: bool) -> Option<Ask> {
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

/// A form-mode `elicitation/create` the bot can show: a form with one string
/// field, which offers choices when it lists them and takes free text when it
/// lists none. A URL, several fields, or a field of another type is one the
/// bot declines.
fn question(params: &Value) -> Option<(Ask, Form)> {
	if params.get("url").is_some() || lines::str_at(params, "/mode").is_some_and(|mode| mode != "form") {
		return None;
	}
	let properties = params.pointer("/requestedSchema/properties")?.as_object()?;
	let [(field, property)] = properties.iter().collect::<Vec<_>>()[..] else {
		return None;
	};
	if lines::str_at(property, "/type") != Some("string") {
		return None;
	}
	let (names, values): (Vec<String>, Vec<String>) = if let Some(titled) = property.get("oneOf") {
		titled
			.as_array()?
			.iter()
			.map(|option| {
				let value = lines::str_at(option, "/const")?;
				let name = lines::str_at(option, "/title").unwrap_or(value);
				Some((name.to_owned(), value.to_owned()))
			})
			.collect::<Option<Vec<_>>>()?
			.into_iter()
			.unzip()
	} else if let Some(listed) = property.get("enum") {
		let values: Vec<String> = listed
			.as_array()?
			.iter()
			.map(|value| value.as_str().map(str::to_owned))
			.collect::<Option<_>>()?;
		(values.clone(), values)
	} else {
		(Vec::new(), Vec::new())
	};
	let message = lines::str_at(params, "/message")?;
	let prompt = match lines::str_at(property, "/description").or_else(|| lines::str_at(property, "/title")) {
		Some(label) if label != message => format!("{message}\n\n{label}"),
		_ => message.to_owned(),
	};
	let free_text = values.is_empty();
	let ask = asking(Asking::Question, prompt, names, free_text)?;
	Some((
		ask,
		Form::Question {
			field: field.clone(),
			values,
		},
	))
}

#[cfg(test)]
mod tests;
