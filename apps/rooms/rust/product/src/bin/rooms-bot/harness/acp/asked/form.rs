//! What a form-mode `elicitation/create` asks, as the bot shows it: one
//! question per field, asked one after another under one held request, with
//! each answer gathered into the content the adapter reads once the last
//! field is answered.
//!
//! A choice field may name another field of the same form for a written
//! answer beside its choices, under [`name_written_answer`]. An adapter that
//! pairs its fields that way says so in the request, and the bot then asks
//! the pair as one question that takes a pick, a written answer, or both.
//! The choice may also name, under [`name_written_only_choice`], the value
//! it takes when the answer is only written.
use super::asking;
use crate::bot::harness::{Ask, Asking, lines::str_at};
use rooms_application::live::transcript::{Answer, MAX_BODY_BYTES};
use serde_json::{Map, Value};

/// The `_meta` key on a choice property that names the field its written
/// answer goes in.
const WRITTEN_ANSWER: &str = "rooms.glowcap.dev:writtenAnswerField";

/// The `_meta` key on a choice property, beside [`WRITTEN_ANSWER`], that
/// names the value the choice takes when the answer is only written.
const WRITTEN_ONLY: &str = "rooms.glowcap.dev:writtenOnlyChoice";

/// Name `field` as the one a written answer to the choice `property` goes
/// in, and say whether it is named. A property that is not an object, or
/// whose `_meta` is not one, is left as it is and asked field by field.
pub fn name_written_answer(property: &mut Value, field: &str) -> bool {
	name(property, WRITTEN_ANSWER, field)
}

/// Name `value` as the one the choice `property` takes when the answer
/// gives a written answer and no pick, and say whether it is named. The
/// choice need not list `value`, so an adapter can take an option it
/// offers for the written answer off the list and still receive it. A
/// property that is not an object, or whose `_meta` is not one, is left as
/// it is.
pub fn name_written_only_choice(property: &mut Value, value: &str) -> bool {
	name(property, WRITTEN_ONLY, value)
}

/// Set `key` to `value` in the `_meta` of `property`, and say whether it is
/// set.
fn name(property: &mut Value, key: &str, value: &str) -> bool {
	let Some(property) = property.as_object_mut() else {
		return false;
	};
	let meta = property.entry("_meta").or_insert_with(|| Value::Object(Map::new()));
	let Some(meta) = meta.as_object_mut() else {
		return false;
	};
	meta.insert(key.into(), value.into());
	true
}

/// Name `written` as the field a written answer to `choice` goes in, when
/// `choice` is a field of `properties` that chooses from a list and
/// `written` is a plain written field beside it, and say whether it is
/// named.
pub fn pair_written_answer(properties: &mut Map<String, Value>, choice: &str, written: &str) -> bool {
	let shaped = |field: &str| properties.get(field).and_then(shape);
	let pairs = matches!(shaped(choice), Some(Shape::Choice { .. })) && matches!(shaped(written), Some(Shape::Written));
	pairs
		&& properties
			.get_mut(choice)
			.is_some_and(|property| name_written_answer(property, written))
}

/// The field a property names for a written answer beside its choices.
fn written_answer(property: &Value) -> Option<&Value> {
	property.get("_meta")?.get(WRITTEN_ANSWER)
}

/// The choices of a yes-or-no field, in the order their answers take.
const YES_NO: [&str; 2] = ["Yes", "No"];

/// What a field takes, and the content value an answer becomes.
enum Kind {
	/// One of `values`, as the chosen value.
	One(Vec<String>),
	/// Several of `values`, as an array holding the one chosen value.
	Several(Vec<String>),
	/// What the person writes.
	Written,
	/// Yes or no, as `true` or `false`.
	YesNo,
}

/// A written answer a choice takes beside its options.
struct Written {
	/// The field the written answer goes in.
	field: String,
	/// The value the choice takes when the answer is only written. Without
	/// one, such an answer leaves the choice out of the content.
	alone: Option<String>,
}

impl Written {
	/// The written answer `property` names, inside `Some`. The inner value is
	/// none when it names none, and the outer one is none when what it names
	/// is not text or names a written-only value with no written answer.
	fn read(property: &Value) -> Option<Option<Self>> {
		let meta = property.get("_meta");
		let alone = match meta.and_then(|meta| meta.get(WRITTEN_ONLY)) {
			Some(value) => Some(value.as_str()?.to_owned()),
			None => None,
		};
		let Some(field) = written_answer(property) else {
			return alone.is_none().then_some(None);
		};
		Some(Some(Self {
			field: field.as_str()?.to_owned(),
			alone,
		}))
	}

	/// The bytes of the field name and value it keeps.
	fn bytes(&self) -> usize {
		self.field.len() + self.alone.as_ref().map_or(0, String::len)
	}
}

/// One question of the form.
struct Question {
	field: String,
	kind: Kind,
	written: Option<Written>,
}

impl Question {
	/// The bytes of the field names and values the question keeps for its
	/// answer.
	fn bytes(&self) -> usize {
		let values = match &self.kind {
			Kind::One(values) | Kind::Several(values) => values.iter().map(String::len).sum(),
			Kind::Written | Kind::YesNo => 0,
		};
		self.field.len() + self.written.as_ref().map_or(0, Written::bytes) + values
	}

	/// The content `answer` gives, or none when the question does not offer
	/// it: a pick the question lists, a written answer where it takes one, or
	/// both where it takes both. A written answer with no pick gives the
	/// choice its written-only value when the question names one.
	fn content(&self, answer: &Answer) -> Option<Vec<(String, Value)>> {
		let text = (!answer.text.is_empty()).then(|| Value::String(answer.text.clone()));
		let mut given = Vec::new();
		match &self.kind {
			Kind::Written => {
				if answer.choice.is_some() {
					return None;
				}
				given.push((self.field.clone(), text?));
			}
			Kind::YesNo => {
				if text.is_some() {
					return None;
				}
				let yes = match answer.choice? {
					0 => true,
					1 => false,
					_ => return None,
				};
				given.push((self.field.clone(), Value::Bool(yes)));
			}
			Kind::One(values) | Kind::Several(values) => {
				let alone = || self.written.as_ref()?.alone.clone().filter(|_| text.is_some());
				let chosen = match answer.choice {
					Some(choice) => Some(values.get(usize::from(choice))?.clone()),
					None => alone(),
				};
				if let Some(value) = chosen {
					let value = match self.kind {
						Kind::Several(_) => Value::Array(vec![Value::String(value)]),
						_ => Value::String(value),
					};
					given.push((self.field.clone(), value));
				}
				if let Some(text) = text {
					given.push((self.written.as_ref()?.field.clone(), text));
				}
			}
		}
		(!given.is_empty()).then_some(given)
	}
}

/// The bytes of what a question shows.
fn shown(ask: &Ask) -> usize {
	ask.prompt.len() + ask.choices.iter().map(String::len).sum::<usize>()
}

/// A form being asked: the question being asked, the questions still to
/// ask with what each shows, and the content gathered so far.
/// [`Form::read`] holds what all of them keep within one entry's
/// [`MAX_BODY_BYTES`].
pub(super) struct Form {
	asking: Question,
	/// The questions after the one being asked, the next one last.
	waiting: Vec<(Question, Ask)>,
	content: Map<String, Value>,
	/// The bytes of the field names and values in `content`.
	gathered: usize,
}

/// What an answer to the question being asked does to its form.
pub(super) enum Next {
	/// The answer is not one the question offers, so the form is declined.
	Declined,
	/// The answer is gathered, and the form asks its next question.
	Asks(Ask),
	/// The answer completes the form with this content.
	Accepted(Value),
}

impl Form {
	/// A form-mode `elicitation/create` the bot can show, and what its first
	/// question shows. The form's fields are asked in the order of their
	/// names: a JSON object keeps no order, and `serde_json` as this crate
	/// builds it reads an object into a map sorted by name. A URL, no field,
	/// a field of a type the bot cannot ask or with nothing to show, a
	/// written-answer field that is
	/// missing or not a plain written field, a question the transcript cannot
	/// hold, or questions that together keep more than one entry's
	/// [`MAX_BODY_BYTES`] is a form the bot declines.
	pub(super) fn read(params: &Value) -> Option<(Ask, Self)> {
		if params.get("url").is_some() || params.get("mode").is_some_and(|mode| mode != "form") {
			return None;
		}
		let message = str_at(params, "/message")?;
		let properties = params.pointer("/requestedSchema/properties")?.as_object()?;
		let mut written = Vec::new();
		for property in properties.values() {
			if let Some(named) = written_answer(property) {
				let named = named.as_str()?;
				let target = properties.get(named)?;
				if !matches!(shape(target)?, Shape::Written) || written_answer(target).is_some() {
					return None;
				}
				written.push(named);
			}
		}
		let mut asked = Vec::new();
		let mut kept = 0;
		for (field, property) in properties {
			if written.contains(&field.as_str()) {
				continue;
			}
			let first = asked.is_empty();
			let (question, ask) = question(field, property, message, first)?;
			// What the form holds, as [`Form::bytes`] counts it: the first
			// question's display goes out at once and is not held.
			kept += question.bytes() + if first { 0 } else { shown(&ask) };
			if kept > MAX_BODY_BYTES {
				return None;
			}
			asked.push((question, ask));
		}
		asked.reverse();
		let (asking, first) = asked.pop()?;
		Some((
			first,
			Self {
				asking,
				waiting: asked,
				content: Map::new(),
				gathered: 0,
			},
		))
	}

	/// The bytes of every field name and value the form keeps for its
	/// answers, of what its questions still to ask show, and of the answers
	/// it gathered.
	pub(super) fn bytes(&self) -> usize {
		let waiting = self.waiting.iter().map(|(question, ask)| question.bytes() + shown(ask));
		self.asking.bytes() + waiting.sum::<usize>() + self.gathered
	}

	/// Take `answer` to the question being asked.
	pub(super) fn answer(&mut self, answer: &Answer) -> Next {
		let Some(given) = self.asking.content(answer) else {
			return Next::Declined;
		};
		for (field, value) in given {
			self.gathered += field.len() + text_bytes(&value);
			self.content.insert(field, value);
		}
		match self.waiting.pop() {
			Some((next, ask)) => {
				self.asking = next;
				Next::Asks(ask)
			}
			None => Next::Accepted(Value::Object(std::mem::take(&mut self.content))),
		}
	}
}

/// The bytes of the text a gathered value holds.
fn text_bytes(value: &Value) -> usize {
	match value {
		Value::String(text) => text.len(),
		Value::Array(values) => values.iter().map(text_bytes).sum(),
		_ => 0,
	}
}

/// One option a choice lists.
struct Listed {
	value: String,
	/// The name the option is shown by.
	name: String,
	description: Option<String>,
}

/// What a property is, before the form decides how it is asked.
enum Shape {
	/// A list to choose from, and whether several may be chosen.
	Choice {
		options: Vec<Listed>,
		several: bool,
	},
	Written,
	YesNo,
}

/// The shape of `property`, or none for a property the bot cannot ask.
fn shape(property: &Value) -> Option<Shape> {
	match str_at(property, "/type")? {
		"string" => match options(property)? {
			Some(options) => Some(Shape::Choice {
				options,
				several: false,
			}),
			None => Some(Shape::Written),
		},
		"boolean" => Some(Shape::YesNo),
		"array" => Some(Shape::Choice {
			options: options(property.get("items")?)?.filter(|options| !options.is_empty())?,
			several: true,
		}),
		_ => None,
	}
}

/// The options a schema lists by `oneOf` or `anyOf` of `{const, title?,
/// description?}` or by `enum`, inside `Some`. The inner value is none when
/// the schema lists nothing, and the outer one is none when its listing is
/// malformed.
fn options(schema: &Value) -> Option<Option<Vec<Listed>>> {
	if let Some(titled) = schema.get("oneOf").or_else(|| schema.get("anyOf")) {
		let options = titled.as_array()?.iter().map(|option| {
			let value = str_at(option, "/const")?;
			Some(Listed {
				value: value.to_owned(),
				name: str_at(option, "/title").unwrap_or(value).to_owned(),
				description: str_at(option, "/description").map(str::to_owned),
			})
		});
		return Some(Some(options.collect::<Option<_>>()?));
	}
	if let Some(listed) = schema.get("enum") {
		let options = listed.as_array()?.iter().map(|value| {
			let value = value.as_str()?;
			Some(Listed {
				value: value.to_owned(),
				name: value.to_owned(),
				description: None,
			})
		});
		return Some(Some(options.collect::<Option<_>>()?));
	}
	Some(None)
}

/// The question `property` asks as `field`, with what it shows, or none
/// when the bot cannot ask it. A form's `message`, when it has one, leads
/// the `first` question, and a question with nothing to show is one the bot
/// cannot ask.
fn question(field: &str, property: &Value, message: &str, first: bool) -> Option<(Question, Ask)> {
	let label = str_at(property, "/description").or_else(|| str_at(property, "/title"));
	let prompt = match label {
		Some(label) if !first || message.is_empty() => label.to_owned(),
		Some(label) if label != message => format!("{message}\n\n{label}"),
		_ => message.to_owned(),
	};
	if prompt.is_empty() {
		return None;
	}
	let written = Written::read(property)?;
	let (kind, names, described) = match shape(property)? {
		Shape::Choice { options, several } => {
			let described: Vec<String> = options
				.iter()
				.filter_map(|option| Some(format!("- {}: {}", option.name, option.description.as_ref()?)))
				.collect();
			let (values, names) = options.into_iter().map(|option| (option.value, option.name)).unzip();
			let kind = if several {
				Kind::Several(values)
			} else {
				Kind::One(values)
			};
			(kind, names, described)
		}
		Shape::Written => (Kind::Written, Vec::new(), Vec::new()),
		Shape::YesNo => (Kind::YesNo, YES_NO.map(str::to_owned).into(), Vec::new()),
	};
	if written.is_some() && !matches!(kind, Kind::One(_) | Kind::Several(_)) {
		return None;
	}
	let free_text = matches!(kind, Kind::Written) || written.is_some();
	// Each described option is a list item, so the page draws it on a line of
	// its own after the question, where a lone line break would join it to
	// the line before.
	let ask = (!described.is_empty())
		.then(|| {
			let prompt = format!("{prompt}\n\n{}", described.join("\n"));
			asking(Asking::Question, prompt, names.clone(), free_text)
		})
		.flatten()
		.or_else(|| asking(Asking::Question, prompt, names, free_text))?;
	Some((
		Question {
			field: field.to_owned(),
			kind,
			written,
		},
		ask,
	))
}
