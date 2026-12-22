//! Current ACP text held for patches and the final answer.
use super::{AudienceLimit, MAX_PRIOR_UPDATES, Work, updates};
use crate::bot::harness::{
	Act, Signal, Step,
	lines::{self, str_at},
};
use rooms_application::live::transcript::{MAX_BODY_BYTES, MAX_ENTRIES};
use serde_json::Value;
use std::collections::HashMap;

/// An answer and the displayed transcript have smaller limits. This limit
/// covers both kinds of live text, with room for a full transcript's worth
/// of output. The provider can replace or extend a message within this budget.
pub(in crate::bot::harness::acp::v2) const MAX_CURRENT_TEXT_BYTES: usize = MAX_BODY_BYTES * MAX_ENTRIES;

/// What sets one of the agent's messages apart from the one before it, in
/// the answer and in the steps that show it being written.
const PARAGRAPH: &str = "\n\n";

#[derive(Default)]
pub(super) struct TextBudget {
	bytes: usize,
	ids: usize,
}

/// Which of the agent's words an update writes.
#[derive(Clone, Copy)]
pub(super) enum Words {
	/// Its message, whose text answers.
	Message,
	/// Its reasoning.
	Thought,
}

impl Words {
	fn act(self, message: &str, text: String) -> Act {
		match self {
			Self::Message => Act::Prose(text),
			Self::Thought => Act::Reasoning {
				message: Some(message.to_owned()),
				text,
			},
		}
	}
}

impl Work {
	fn prior_words(&self, words: Words, id: &str) -> bool {
		match words {
			Words::Message => self.prior_messages.contains(id),
			Words::Thought => self.prior_thoughts.contains(id),
		}
	}

	/// The answer of the work that ended: the text of the agent's messages
	/// since its last tool call, a paragraph each. Later work starts a new
	/// answer.
	pub(in crate::bot::harness::acp::v2) fn answer(&mut self) -> String {
		let ids = std::mem::take(&mut self.answer);
		let texts: Vec<&str> = ids
			.iter()
			.filter_map(|id| self.messages.get(id))
			.map(|text| text.trim())
			.filter(|text| !text.is_empty())
			.collect();
		texts.join(PARAGRAPH)
	}

	/// Words added to a message. A chunk's text is the step itself, after a
	/// paragraph break when it starts a message that follows another.
	pub(super) fn chunk(&mut self, update: &Value, words: Words, params: &Value) -> Result<Vec<Signal>, AudienceLimit> {
		let id = str_at(update, "/messageId");
		if (self.separate_audiences && id.is_none_or(str::is_empty)) || id.is_some_and(|id| self.prior_words(words, id))
		{
			return Ok(Vec::new());
		}
		let text = updates::text(update);
		if let Some(id) = id
			&& (text.is_some() || self.separate_audiences)
		{
			let text = text.as_deref().unwrap_or_default();
			self.reserve_text(words, id, |held| held + text.len())?;
			let follows = self.opens_paragraph(words, id, text);
			self.began(id, words);
			self.held_texts(words).entry(id.to_owned()).or_default().push_str(text);
			let mut signals = updates::signals(params);
			if follows
				&& let [
					Signal::Step(Step {
						act: Act::Prose(text), ..
					}),
				] = signals.as_mut_slice()
			{
				text.insert_str(0, PARAGRAPH);
			}
			return Ok(signals);
		}
		Ok(updates::signals(params))
	}

	/// A message's whole content, replaced. Text that extends what the message
	/// held is the step. Any other replacement rewrites words already shown,
	/// which a step cannot do, so it is kept as the adapter wrote it. An
	/// update with no `content` leaves the message as it was.
	pub(super) fn replace(&mut self, update: &Value, words: Words) -> Result<Vec<Signal>, AudienceLimit> {
		let (Some(id), Some(content)) = (str_at(update, "/messageId"), update.get("content")) else {
			return Ok(Vec::new());
		};
		if (self.separate_audiences && id.is_empty()) || self.prior_words(words, id) {
			return Ok(Vec::new());
		}
		let text = lines::texts(content.as_array().into_iter().flatten());
		self.reserve_text(words, id, |_| text.len())?;
		let follows = self.opens_paragraph(words, id, &text);
		self.began(id, words);
		let held = self.held_texts(words).entry(id.to_owned()).or_default();
		let added = text.strip_prefix(held.as_str()).map(str::to_owned);
		*held = text;
		Ok(match added {
			Some(added) if added.is_empty() => Vec::new(),
			Some(added) if follows => vec![Signal::Step(Step::of(words.act(id, PARAGRAPH.to_owned() + &added)))],
			Some(added) => vec![Signal::Step(Step::of(words.act(id, added)))],
			None => vec![Signal::Step(Step::of(Act::Raw {
				name: str_at(update, "/sessionUpdate").unwrap_or_default().to_owned(),
				line: update.to_string(),
			}))],
		})
	}

	/// Charge both text kinds together. A message ID can also be held in
	/// the answer's ordered list. Keep ID charges until the turn rolls over.
	fn reserve_text(
		&mut self,
		words: Words,
		id: &str,
		length: impl FnOnce(usize) -> usize,
	) -> Result<(), AudienceLimit> {
		if !self.separate_audiences {
			return Ok(());
		}
		let previous = self.held_texts(words).get(id).map(String::len);
		let old_len = previous.unwrap_or_default();
		let mut bytes = self.text_budget.bytes - old_len + length(old_len);
		let ids = self.text_budget.ids + usize::from(previous.is_none());
		if previous.is_none() {
			bytes += id.len() * if matches!(words, Words::Message) { 2 } else { 1 };
		}
		if bytes > MAX_CURRENT_TEXT_BYTES || ids > MAX_PRIOR_UPDATES {
			return Err(AudienceLimit::CurrentText);
		}
		self.text_budget = TextBudget { bytes, ids };
		Ok(())
	}

	pub(super) fn release_text(&mut self, id: &str, words: Words) {
		if let Some(removed) = self.held_texts(words).remove(id) {
			self.text_budget.bytes -= removed.len();
		}
	}

	pub(super) fn clear_text(&mut self) {
		self.messages.clear();
		self.thoughts.clear();
		self.answer.clear();
		self.text_budget = TextBudget::default();
	}

	/// The texts that hold `words`.
	fn held_texts(&mut self, words: Words) -> &mut HashMap<String, String> {
		match words {
			Words::Message => &mut self.messages,
			Words::Thought => &mut self.thoughts,
		}
	}

	/// Whether `adds` gives message `id` its first words after another
	/// message of the turn has some, which a paragraph break sets apart.
	fn opens_paragraph(&self, words: Words, id: &str, adds: &str) -> bool {
		let blank = |text: &String| text.trim().is_empty();
		matches!(words, Words::Message)
			&& !adds.trim().is_empty()
			&& self.messages.get(id).is_none_or(blank)
			&& self.messages.iter().any(|(other, text)| other != id && !blank(text))
	}

	/// The first words of a message join the answer.
	fn began(&mut self, id: &str, words: Words) {
		if matches!(words, Words::Message) && !self.messages.contains_key(id) {
			self.answer.push(id.to_owned());
		}
	}
}
