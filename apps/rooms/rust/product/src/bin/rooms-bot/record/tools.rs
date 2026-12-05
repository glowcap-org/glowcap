//! Tool uses: an entry opens active when the tool use begins and settles when
//! its end arrives, with the result in the body. A tool's input and result
//! are exact text, apart from a change to a file, which is a diff. A task
//! handed to a subagent links the subagent's own transcript.
use super::{Label, Record, label::exchange, text};
use crate::bot::harness::{Edit, Tool};
use rooms_application::live::{
	Held,
	transcript::{Body, Change, Ending, EntryId, Item, ItemState, MAX_ENTRIES, MAX_ITEMS, Refusal, Status},
};

/// The longest key a record pairs. A key past it opens its entry unpaired, so
/// the table holds a bounded number of bounded keys.
pub const MAX_KEY_BYTES: usize = 128;

/// Where a tool use stands.
pub enum Slot {
	Open(EntryId),
	/// A task handed to the subagent whose transcript runs at `number`.
	Agent {
		id: EntryId,
		number: Held,
	},
	/// Ended once. A second end is counted.
	Ended,
	/// The agent's checklist, whose end holds nothing a reader needs.
	Plan,
}

impl Record {
	pub(super) fn begin(&mut self, key: String, tool: Tool, at: u64) {
		self.end_run(at);
		let apart = match &tool {
			Tool::Agent {
				name,
				task,
				steps_named: true,
				..
			} => Some((name.clone(), task.clone())),
			_ => None,
		};
		let (label, title, body) = self.tool(tool);
		if let Some((name, task)) = apart
			&& let Some((id, number)) = self.hand(&key, name.as_deref(), &title, &task, at)
		{
			self.keep(key, Slot::Agent { id, number });
			return;
		}
		if let Some(id) = self.open(label, title, body, Status::Active, false, at) {
			self.keep(key, Slot::Open(id));
		}
	}

	pub(super) fn end(&mut self, key: &str, failed: bool, result: String, cut: bool, at: u64) {
		self.end_run(at);
		let status = if failed { Status::Failed } else { Status::Done };
		let Some(place) = self.keys.iter().rposition(|(held, _)| held == key) else {
			self.unplaced.unknown_end = self.unplaced.unknown_end.saturating_add(1);
			return;
		};
		let slot = std::mem::replace(&mut self.keys[place].1, Slot::Ended);
		match slot {
			Slot::Ended => self.unplaced.repeated_end = self.unplaced.repeated_end.saturating_add(1),
			Slot::Plan => {
				if failed {
					self.notice(&text::checklist_failed(&result), at);
				}
			}
			Slot::Agent { id, number } => {
				self.finish(number, failed, &result, cut, at);
				self.settle(id, status, at);
			}
			Slot::Open(id) => {
				let diff = matches!(self.body(id), Some(Body::Diff { .. }));
				let text = match self.body(id) {
					Some(Body::Diff { .. }) if failed => Some(text::note(&result)),
					Some(Body::Diff { .. }) => None,
					_ if result.is_empty() => None,
					Some(Body::Exchange { .. }) => Some(result),
					_ => Some(format!("\n\n{result}")),
				};
				// A cut result is part of an output, and an edit's diff is whole.
				let partial = cut && !diff;
				let refused = text
					.filter(|text| !partial && !text.is_empty())
					.and_then(|text| self.send(Change::Append { id, text }).err());
				let trim = match refused {
					Some(Refusal::Size) => true,
					Some(refusal) => {
						self.unplaced.refuse(refusal);
						false
					}
					None => partial,
				};
				if trim {
					self.apply(Change::Trim { id });
				}
				self.settle(id, status, at);
			}
		}
	}

	/// Show the checklist. The agent's own keeps one entry that each writing
	/// replaces, and when the transcript no longer holds it the checklist
	/// opens again. A subagent's opens an entry each time.
	pub(super) fn checklist(&mut self, key: Option<String>, items: Vec<Item>, own: bool, at: u64) {
		self.end_run(at);
		let total = items.len();
		let items: Vec<Item> = items
			.into_iter()
			.take(MAX_ITEMS)
			.map(|item| Item {
				text: text::title(&item.text).text,
				state: item.state,
			})
			.collect();
		if total > items.len() {
			let cut = u32::try_from(total - items.len()).unwrap_or(u32::MAX);
			self.unplaced.cut_items = self.unplaced.cut_items.saturating_add(cut);
		}
		let done = items.iter().filter(|item| item.state == ItemState::Done).count();
		let title = text::checked(done, items.len());
		let body = Body::List(items);
		if let Some(key) = key {
			self.keep(key, Slot::Plan);
		}
		let held = self.plan.filter(|_| own).and_then(|id| self.source.state().entry(id));
		let Some((id, same)) = held.map(|entry| (entry.id, entry.title == title)) else {
			let status = if own { Status::Active } else { Status::Done };
			let id = self.open(Label::Plan, title, body, status, false, at);
			if own {
				self.plan = id;
			}
			return;
		};
		if self.apply(Change::Rewrite { id, body }) && !same {
			self.apply(Change::Retitle { id, title });
		}
	}

	/// Hold `key` for its end. The table keeps the newest keys of the most
	/// entries a transcript holds.
	/// Settle every tool use still open as failed and close every subagent
	/// as lost, because the run that began them ended. A key of that run
	/// pairs nothing after.
	pub(super) fn abandon(&mut self, at: u64) {
		self.close_subagents(Ending::Lost, at);
		for (_, slot) in std::mem::take(&mut self.keys) {
			if let Slot::Open(id) | Slot::Agent { id, .. } = slot
				&& self
					.source
					.state()
					.entry(id)
					.is_some_and(|entry| !entry.status.settled())
			{
				self.settle(id, Status::Failed, at);
			}
		}
	}

	fn keep(&mut self, key: String, slot: Slot) {
		if key.len() > MAX_KEY_BYTES {
			self.unplaced.long_key = self.unplaced.long_key.saturating_add(1);
			return;
		}
		if self
			.keys
			.iter()
			.any(|(held, slot)| *held == key && !matches!(slot, Slot::Ended))
		{
			self.unplaced.repeated_begin = self.unplaced.repeated_begin.saturating_add(1);
		}
		// A running subagent's key stays, so its end still closes it.
		if self.keys.len() >= MAX_ENTRIES
			&& let Some(oldest) = self
				.keys
				.iter()
				.position(|(_, slot)| !matches!(slot, Slot::Agent { .. }))
		{
			self.keys.remove(oldest);
		}
		self.keys.push_back((key, slot));
	}

	/// The label, title, and exact body a tool use opens with. A task this
	/// record does not hand to a transcript of its own reads as the task and
	/// its answer.
	fn tool(&self, tool: Tool) -> (Label, String, Body) {
		let line = |text: &str| text::title(text).text;
		match tool {
			Tool::Read { path } => (Label::Read, line(&self.places.shown(&path)), exchange(path)),
			Tool::Edit { path, edit } => {
				let patch = match edit {
					Edit::Replace { old, new } => text::patch(&old, &new),
					Edit::Write { content } => text::patch("", &content),
					Edit::Patch { hunks } => hunks,
				};
				(Label::Edit, line(&self.places.shown(&path)), Body::Diff { path, patch })
			}
			Tool::Search { pattern } => (Label::Search, line(&pattern), exchange(pattern)),
			Tool::Run { command } => (Label::Run, line(&command), exchange(command)),
			Tool::Fetch { target } => (Label::Fetch, line(&target), exchange(target)),
			Tool::Agent {
				name, summary, task, ..
			} => {
				let about = text::handed(name.as_deref(), summary.as_deref(), &task);
				(Label::Task, line(&about), exchange(task))
			}
			Tool::Other { name, input } => (Label::Tool, line(&name), exchange(input)),
		}
	}
}
