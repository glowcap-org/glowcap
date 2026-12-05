//! The changes a transcript takes, and how one applies.
//!
//! A change is checked whole against the state before anything moves, so a
//! refusal leaves the transcript as it was. Trimming a body and forgetting an
//! entry are changes like the rest, so a copy learns of them the way it
//! learns of everything else.
use super::{
	Answer, Body, Content, Entry, EntryId, MAX_BODY_BYTES, MAX_BYTES, MAX_ENTRIES, MAX_TITLE_BYTES, Progress, Refusal,
	Status, Transcript, plain,
};
use crate::live::{Control, Linked};
use alloc::{boxed::Box, string::String, vec::Vec};
use serde::{Deserialize, Serialize};

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case", deny_unknown_fields)]
pub enum Change {
	Title(String),
	/// Closing is the last change to the head. It drops every control, the
	/// head's and each waiting request's, and a closed transcript takes only
	/// trimming and forgetting.
	Progress(Progress),
	/// The control that stops the work, or none.
	Stop(Option<Control>),
	/// The object the work runs within, in place of any before it.
	Within(Linked),
	/// A new entry, after every entry before it.
	Open(Box<Entry>),
	/// More text at the end of a text, data, or diff body.
	Append {
		id: EntryId,
		text: String,
	},
	/// A new body in place of the old one. A request changes only by being
	/// settled, and a link to a child stands as its entry opened, so this
	/// refuses either, in place or in the new body.
	Rewrite {
		id: EntryId,
		body: Body,
	},
	Retitle {
		id: EntryId,
		title: String,
	},
	/// A status moved forward. `at` is when, kept once the entry settles.
	Move {
		id: EntryId,
		status: Status,
		at: u64,
	},
	/// A request's one answer. It takes the control's place, so a second
	/// answer finds nothing to settle.
	Settle {
		id: EntryId,
		answer: Answer,
		status: Status,
		at: u64,
	},
	/// A body dropped to stay within the transcript's bytes. A link to a
	/// child holds none, so it stands.
	Trim {
		id: EntryId,
	},
	/// An entry dropped to stay within the transcript's count.
	Forget {
		id: EntryId,
	},
}

/// What a checked change needs of the transcript's bounds.
#[derive(Default)]
struct Need {
	/// The entry the change acts on, which making room must leave alone.
	target: Option<EntryId>,
	/// Whether the change adds an entry.
	adds: bool,
	/// Body bytes the change lets go of, and body bytes it brings.
	freed: usize,
	brought: usize,
}

impl Transcript {
	fn find(&self, id: EntryId) -> Result<(usize, &Entry), Refusal> {
		let at = self.position(id).ok_or(Refusal::Unknown)?;
		Ok((at, &self.entries[at]))
	}

	/// Check `change` against everything but room, and say what room it needs.
	fn need(&self, change: &Change) -> Result<Need, Refusal> {
		let retention = matches!(change, Change::Trim { .. } | Change::Forget { .. });
		if self.closed() && !retention {
			return Err(Refusal::Closed);
		}
		let mut need = Need::default();
		match change {
			Change::Title(title) => plain::check(title, MAX_TITLE_BYTES)?,
			Change::Progress(Progress::Working | Progress::Waiting) if self.head.progress == Progress::Idle => {
				return Err(Refusal::Idle);
			}
			Change::Progress(_) | Change::Within(_) => {}
			Change::Stop(stop) => {
				if let Some(refusal) = self.head.progress.unstoppable()
					&& stop.is_some()
				{
					return Err(refusal);
				}
			}
			Change::Open(entry) => {
				entry.check()?;
				if let Some(refusal) = self.head.progress.unheard()
					&& matches!(&entry.content, Content::Body(body) if body.holds_control())
				{
					return Err(refusal);
				}
				if entry.id.0 < self.next || entry.id.0 == u32::MAX {
					return Err(Refusal::Identity);
				}
				need.adds = true;
				need.brought = entry.content.budget();
			}
			Change::Append { id, text } => {
				let (_, entry) = self.find(*id)?;
				let Content::Body(body) = &entry.content else {
					return Err(Refusal::Form);
				};
				if !body.grows() {
					return Err(Refusal::Form);
				}
				if body.bytes() + text.len() > MAX_BODY_BYTES {
					return Err(Refusal::Size);
				}
				need.brought = text.len();
			}
			Change::Rewrite { id, body } => {
				let (_, entry) = self.find(*id)?;
				let fixed = |body: &Body| matches!(body, Body::Request(_) | Body::Child(_));
				if matches!(&entry.content, Content::Body(held) if fixed(held)) || matches!(body, Body::Child(_)) {
					return Err(Refusal::Form);
				}
				body.check()?;
				if let Some(refusal) = self.head.progress.unheard()
					&& body.holds_control()
				{
					return Err(refusal);
				}
				if let Body::Request(request) = body {
					request.stands(entry.status)?;
				}
				need.freed = entry.content.budget();
				need.brought = body.budget();
			}
			Change::Retitle { id, title } => {
				self.find(*id)?;
				plain::check(title, MAX_TITLE_BYTES)?;
			}
			Change::Move { id, status, at } => {
				if *at > super::MAX_MOMENT {
					return Err(Refusal::Time);
				}
				let (_, entry) = self.find(*id)?;
				if status.rank() <= entry.status.rank() {
					return Err(Refusal::Order);
				}
				// A request a copy can see settles only with its answer.
				if status.settled() && matches!(entry.content, Content::Body(Body::Request(_))) {
					return Err(Refusal::Form);
				}
			}
			Change::Settle { id, answer, status, at } => {
				if *at > super::MAX_MOMENT {
					return Err(Refusal::Time);
				}
				let (_, entry) = self.find(*id)?;
				if entry.status.settled() {
					return Err(Refusal::Settled);
				}
				// A state that does not hold the request is sent the status
				// it moved to, never the answer.
				let Content::Body(Body::Request(request)) = &entry.content else {
					return Err(Refusal::Form);
				};
				request.settles(answer, *status)?;
				need.freed = super::MAX_ANSWER_BYTES;
				need.brought = answer.text.len();
			}
			Change::Trim { id } => {
				let (_, entry) = self.find(*id)?;
				if !entry.content.trims() {
					return Err(Refusal::Form);
				}
				need.freed = entry.content.budget();
			}
			Change::Forget { id } => {
				let (at, entry) = self.find(*id)?;
				// A brief follower holds only these, and nothing a copy is
				// sent could put an older entry in a forgotten one's place.
				if self.brief().contains(&Some(at)) {
					return Err(Refusal::Order);
				}
				need.freed = entry.content.budget();
			}
		}
		self.check_reference_change(change)?;
		need.target = match change {
			Change::Append { id, .. } | Change::Rewrite { id, .. } | Change::Settle { id, .. } => Some(*id),
			_ => None,
		};
		Ok(need)
	}

	pub(super) fn apply_change(&mut self, change: Change) -> Result<(), Refusal> {
		let need = self.need(&change)?;
		if need.adds && self.entries.len() == MAX_ENTRIES {
			return Err(Refusal::Full);
		}
		if self.body_budget() - need.freed + need.brought > MAX_BYTES {
			return Err(Refusal::Full);
		}
		self.commit(change);
		Ok(())
	}

	/// Make the change `need` accepted. Every lookup here succeeded there.
	fn commit(&mut self, change: Change) {
		match change {
			Change::Title(title) => self.head.title = title,
			Change::Progress(progress) => {
				self.head.progress = progress;
				if progress.unstoppable().is_some() {
					self.head.stop = None;
				}
				if progress.unheard().is_some() {
					for entry in &mut self.entries {
						if let Content::Body(Body::Request(request)) = &mut entry.content {
							request.control = None;
						}
					}
				}
			}
			Change::Stop(stop) => self.head.stop = stop,
			Change::Within(within) => self.head.within = Some(within),
			Change::Open(entry) => {
				self.next = entry.id.0 + 1;
				self.entries.push(*entry);
			}
			Change::Append { id, text } => {
				if let Some(Content::Body(body)) = self.content(id)
					&& let Some(grown) = body.growing()
				{
					grown.push_str(&text);
				}
			}
			Change::Rewrite { id, body } => {
				if let Some(content) = self.content(id) {
					*content = Content::Body(body);
				}
			}
			Change::Retitle { id, title } => {
				if let Some(entry) = self.entry_mut(id) {
					entry.title = title;
				}
			}
			Change::Move { id, status, at } => {
				if let Some(entry) = self.entry_mut(id) {
					entry.settle(status, at);
				}
			}
			Change::Settle { id, answer, status, at } => {
				if let Some(entry) = self.entry_mut(id) {
					entry.settle(status, at);
					if let Content::Body(Body::Request(request)) = &mut entry.content {
						request.answer = Some(answer);
						request.control = None;
					}
				}
			}
			Change::Trim { id } => {
				if let Some(content) = self.content(id) {
					*content = Content::Trimmed;
				}
			}
			Change::Forget { id } => {
				if let Some(at) = self.position(id) {
					self.entries.remove(at);
					self.gone = self.gone.saturating_add(1);
				}
			}
		}
	}

	fn entry_mut(&mut self, id: EntryId) -> Option<&mut Entry> {
		self.position(id).map(|at| &mut self.entries[at])
	}
	fn content(&mut self, id: EntryId) -> Option<&mut Content> {
		self.entry_mut(id).map(|entry| &mut entry.content)
	}

	/// The changes that make room for a producer's `change`. When the count
	/// is full, one entry a brief follower does not hold is forgotten, the
	/// oldest settled one or else the oldest. Then the oldest bodies are
	/// trimmed until the bytes fit, settled entries before unsettled ones. A
	/// request waiting for its answer is never given up.
	///
	/// A source freezes when it closes. Unlike a projected copy, it must
	/// open entries with their bodies and retain a request awaiting an answer.
	pub(super) fn fit_change(&self, change: &Change) -> Result<Vec<Change>, Refusal> {
		if self.closed() {
			return Err(Refusal::Closed);
		}
		if let Change::Trim { id } | Change::Forget { id } = change
			&& self.find(*id)?.1.waits()
		{
			return Err(Refusal::Waiting);
		}
		let need = self.need(change)?;
		if matches!(change, Change::Open(entry) if !matches!(entry.content, Content::Body(_))) {
			return Err(Refusal::Form);
		}
		let mut room = Vec::new();
		let mut forgotten = None;
		if need.adds && self.entries.len() == MAX_ENTRIES {
			let brief = self.brief();
			let kept = |(at, entry): &(usize, &Entry)| brief.contains(&Some(*at)) || entry.waits();
			let mut older = self
				.entries
				.iter()
				.enumerate()
				.filter(|held| !kept(held))
				.map(|(_, entry)| entry);
			let entry = older.clone().find(|entry| entry.status.settled()).or(older.next());
			let entry = entry.ok_or(Refusal::Full)?;
			forgotten = Some((entry.id, entry.content.budget()));
			room.push(Change::Forget { id: entry.id });
		}
		let mut bytes = self.body_budget() - need.freed + need.brought - forgotten.map_or(0, |(_, bytes)| bytes);
		for settled in [true, false] {
			for entry in &self.entries {
				if bytes <= MAX_BYTES {
					return Ok(room);
				}
				let spared =
					Some(entry.id) == need.target || Some(entry.id) == forgotten.map(|(id, _)| id) || entry.waits();
				if spared || entry.status.settled() != settled || !entry.content.trims() {
					continue;
				}
				bytes -= entry.content.budget();
				room.push(Change::Trim { id: entry.id });
			}
		}
		if bytes <= MAX_BYTES {
			Ok(room)
		} else {
			Err(Refusal::Full)
		}
	}
}

impl Entry {
	fn settle(&mut self, status: Status, at: u64) {
		self.status = status;
		if status.settled() {
			self.ended = Some(at);
		}
	}
}
