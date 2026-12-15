//! Subagents. A task the agent hands to a subagent opens a transcript of the
//! subagent's own under the turn's, at a number the record gives once, and
//! the entry that hands it links it. The subagent's steps, which name the
//! step that began it, go to its transcript in the order they arrive. When
//! that step ends the transcript closes, saying the answer the subagent gave
//! when none of its own words arrived.
//!
//! Past [`MAX_RUNNING`] at once, a task reads as a tool use and its steps
//! stand beside the agent's own, so a turn holds a bounded number of
//! transcripts.
use super::{
	Label, Out, Record, Unplaced, opening, text,
	tools::{MAX_KEY_BYTES, Slot},
};
use crate::bot::harness::{Act, Step};
use rooms_application::live::{
	Held, Linked,
	transcript::{Body, Change, Ending, EntryId, Status},
};

/// The most subagents a record follows in transcripts of their own at once.
pub const MAX_RUNNING: usize = 8;

/// What a record is. A turn's record hands tasks to subagents in transcripts
/// of its own, and a subagent's hands nothing on and declines no reply.
pub enum Role {
	/// The subagents running, oldest first.
	Turn(Vec<Subagent>),
	Subagent,
}

impl Role {
	fn running(&mut self) -> Option<&mut Vec<Subagent>> {
		match self {
			Self::Turn(running) => Some(running),
			Self::Subagent => None,
		}
	}
}

pub struct Subagent {
	/// The key of the tool use that began it, which its steps name.
	key: String,
	number: Held,
	record: Record,
}

impl Record {
	/// Hand `task` to a subagent named `name` in a transcript of its own,
	/// opened under this one at a new number and linked from an entry titled
	/// `title`. The entry and the number, or none when this record hands
	/// nothing on, already follows as many as it may, cannot pair the key, or
	/// has no number left.
	pub(super) fn hand(
		&mut self,
		key: &str,
		name: Option<&str>,
		title: &str,
		task: &str,
		at: u64,
	) -> Option<(EntryId, Held)> {
		let Role::Turn(running) = &self.role else {
			return None;
		};
		if running.len() >= MAX_RUNNING || key.len() > MAX_KEY_BYTES {
			return None;
		}
		let producer = name.unwrap_or(&self.source.state().head().producer).to_owned();
		let mut head = opening(title, &producer).ok()?;
		head.stop = None;
		let mut record = Self::opened(head, (task, None), self.places.clone(), Role::Subagent, at).ok()?;
		let number = self.reserve()?;
		let mark = self.pending.mark();
		let linked = Linked {
			kind: self.transcript.clone(),
			reference: number,
		};
		let id = self.open(
			Label::Subagent,
			title.to_owned(),
			Body::Child(linked),
			Status::Active,
			false,
			at,
		)?;
		let state = Box::new(record.transcript().clone());
		self.pending.insert(mark, Out::Open { number, state });
		drop(record.take());
		if let Role::Turn(running) = &mut self.role {
			running.push(Subagent {
				key: key.to_owned(),
				number,
				record,
			});
		}
		Some((id, number))
	}

	/// Where the subagent the tool use `key` began runs, while it runs. A key
	/// begun again names its latest, as a tool use's does.
	pub(super) fn running(&self, key: &str) -> Option<usize> {
		let Role::Turn(running) = &self.role else {
			return None;
		};
		running.iter().rposition(|subagent| subagent.key == key)
	}

	/// Take `act` as a step of the subagent running at `place`.
	pub(super) fn delegate(&mut self, place: usize, act: Act, at: u64) {
		let Some(subagent) = self.role.running().and_then(|running| running.get_mut(place)) else {
			return;
		};
		subagent.record.step(Step::of(act), at);
		carry(&mut self.pending, subagent);
	}

	/// Close the transcript of the subagent at `number`, whose tool use ended
	/// with `result`. A `cut` result is part of an answer, so an answer said
	/// from it shows as trimmed.
	pub(super) fn finish(&mut self, number: Held, failed: bool, result: &str, cut: bool, at: u64) {
		let Some(running) = self.role.running() else { return };
		let Some(place) = running.iter().position(|subagent| subagent.number == number) else {
			return;
		};
		let mut subagent = running.remove(place);
		let said = subagent.record.words.of(Label::Said).clone();
		let spoke = subagent
			.record
			.transcript()
			.entries()
			.iter()
			.any(|entry| entry.label == said);
		if !spoke && !result.is_empty() {
			let record = &mut subagent.record;
			record.end_run(at);
			let title = text::title(result).text;
			let said = record.open(
				Label::Said,
				title,
				Body::Text(result.to_owned()),
				Status::Done,
				true,
				at,
			);
			if let Some(id) = said.filter(|id| cut && record.body(*id).is_some()) {
				record.apply(Change::Trim { id });
			}
		}
		subagent
			.record
			.close(if failed { Ending::Failed } else { Ending::Done }, at);
		self.retire(subagent);
	}

	/// Close every subagent still running as the turn closes with `ending`,
	/// and settle the entry that links it as its transcript ended. One still
	/// running when the turn is done never said how it ended.
	pub(super) fn close_subagents(&mut self, ending: Ending, at: u64) {
		let ending = match ending {
			Ending::Done => Ending::Lost,
			other => other,
		};
		for mut subagent in self.role.running().map(std::mem::take).unwrap_or_default() {
			subagent.record.close(ending, at);
			let row = self.keys.iter().find_map(|(key, slot)| match slot {
				Slot::Agent { id, .. } if *key == subagent.key => Some(*id),
				_ => None,
			});
			if let Some(id) = row {
				self.settle(id, super::settled(ending), at);
			}
			self.retire(subagent);
		}
	}

	/// Hand on what a closed subagent's record last made, and count what it
	/// left out as this record's.
	fn retire(&mut self, mut subagent: Subagent) {
		carry(&mut self.pending, &mut subagent);
		self.unplaced.add(subagent.record.unplaced());
	}
}

/// Hand on the changes `subagent`'s record made, as changes under its number.
/// A subagent's record opens no transcript, so it hands on only its own.
fn carry(pending: &mut super::Pending, subagent: &mut Subagent) {
	for out in subagent.record.take() {
		if let Out::Own(change) = out {
			pending.push(Out::Under {
				number: subagent.number,
				change,
			});
		}
	}
}

impl Unplaced {
	fn add(&mut self, other: &Self) {
		let Self {
			unknown_end,
			repeated_end,
			repeated_begin,
			long_key,
			cut_items,
			behind,
			after_close,
			refused,
			last_refusal,
		} = other;
		self.unknown_end = self.unknown_end.saturating_add(*unknown_end);
		self.repeated_end = self.repeated_end.saturating_add(*repeated_end);
		self.repeated_begin = self.repeated_begin.saturating_add(*repeated_begin);
		self.long_key = self.long_key.saturating_add(*long_key);
		self.cut_items = self.cut_items.saturating_add(*cut_items);
		self.behind = self.behind.saturating_add(*behind);
		self.after_close = self.after_close.saturating_add(*after_close);
		self.refused = self.refused.saturating_add(*refused);
		if last_refusal.is_some() {
			self.last_refusal = *last_refusal;
		}
	}
}
