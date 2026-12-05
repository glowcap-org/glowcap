//! What a follow shows of a transcript and of each change to it.
//!
//! Showing drops what the share does not include: a body outside the
//! outline, a control whose word the share lacks, and, at brief depth, every
//! entry but the last one marked as outline and the newest. A shown change is the change to that smaller
//! state, so a copy that applies it stays equal to what its follow shows.
use super::{Body, Change, Content, Ending, Entry, Head, KIND, Progress, Refusal, Request, Transcript, shows_body};
use crate::live::{Depth, Follow, Live, Numbers};
use alloc::{boxed::Box, vec::Vec};

fn shown_head(head: &Head, follow: &Follow) -> Head {
	Head {
		title: head.title.clone(),
		producer: head.producer.clone(),
		progress: head.progress,
		stop: follow.share.control(&head.stop),
		within: head.within.clone(),
		room_askers: head.room_askers.clone(),
	}
}

fn shown_body(body: &Body, follow: &Follow) -> Body {
	match body {
		Body::Request(request) => Body::Request(Request {
			control: follow.share.control(&request.control),
			..request.clone()
		}),
		other => other.clone(),
	}
}

fn shown_entry(entry: &Entry, follow: &Follow) -> Entry {
	let content = match &entry.content {
		Content::Body(body) if shows_body(follow, entry) => Content::Body(shown_body(body, follow)),
		Content::Trimmed if shows_body(follow, entry) => Content::Trimmed,
		_ => Content::Withheld,
	};
	Entry {
		content,
		label: entry.label.clone(),
		said: entry.said.clone(),
		title: entry.title.clone(),
		..*entry
	}
}

impl Live for Transcript {
	const KIND: &'static str = KIND;
	const MAX_SENT_BYTES: usize = super::sent::MAX_SENT_BYTES;
	const MAX_CHANGE_BYTES: usize = super::sent::MAX_CHANGE_BYTES;
	type Change = Change;
	type Refusal = Refusal;

	fn check(&self) -> Result<(), Refusal> {
		Transcript::check(self)
	}
	fn check_source(&self) -> Result<(), Refusal> {
		self.check()?;
		if self
			.entries
			.iter()
			.any(|entry| matches!(entry.content, Content::Withheld))
		{
			return Err(Refusal::Form);
		}
		Ok(())
	}
	fn apply(&mut self, change: Change) -> Result<(), Refusal> {
		self.apply_change(change)
	}
	fn fit(&self, change: &Change) -> Result<Vec<Change>, Refusal> {
		self.fit_change(change)
	}
	fn lost(&self) -> Option<Change> {
		(!Transcript::closed(self)).then_some(Change::Progress(Progress::Closed(Ending::Lost)))
	}
	fn held(&self, out: &mut Numbers) {
		Transcript::held(self, out);
	}
	fn child_kind(&self, number: crate::live::Held) -> Option<&crate::word::Word> {
		Transcript::child_kind(self, number)
	}
	fn shown_reference(
		&self,
		share: &crate::live::Share,
		number: crate::live::Held,
	) -> Option<crate::live::ShownReference<'_>> {
		Transcript::shown_reference(self, share, number)
	}
	fn changes_references(change: &Change) -> bool {
		match change {
			// Opening can forget an older child, even if the new entry holds no reference.
			Change::Stop(_) | Change::Within(_) | Change::Open(_) | Change::Settle { .. } | Change::Forget { .. } => {
				true
			}
			Change::Progress(progress) => progress.unheard().is_some(),
			Change::Rewrite { body, .. } => body.holds_control(),
			// Source trimming leaves children and unanswered requests intact.
			Change::Title(_)
			| Change::Append { .. }
			| Change::Retitle { .. }
			| Change::Move { .. }
			| Change::Trim { .. } => false,
		}
	}
	fn change_held(change: &Change, out: &mut Numbers) {
		change.held(out);
	}

	fn shown(&self, follow: &Follow) -> Self {
		let shown = |entry: &Entry| shown_entry(entry, follow);
		let entries: Vec<_> = match follow.depth {
			Depth::Brief => (self.brief().into_iter().flatten())
				.map(|at| shown(&self.entries[at]))
				.collect(),
			Depth::Whole => self.entries.iter().map(shown).collect(),
		};
		// A transcript holds far fewer entries than this counts.
		let outside = (self.entries.len() - entries.len()) as u32;
		Self {
			head: shown_head(&self.head, follow),
			entries,
			gone: self.gone.saturating_add(outside),
			next: self.next,
		}
	}

	fn shown_change(&self, change: &Change, follow: &Follow, out: &mut Vec<Change>) {
		let brief = follow.depth == Depth::Brief;
		// The entry a change names, when the follow shows it, and whether the
		// follow shows its body.
		let held = |id| {
			let at = self.position(id)?;
			let entry = &self.entries[at];
			(!brief || self.brief().contains(&Some(at))).then(|| (entry, shows_body(follow, entry)))
		};
		match change {
			Change::Title(_) | Change::Progress(_) | Change::Within(_) => out.push(change.clone()),
			Change::Stop(stop) => {
				let shown = follow.share.control(stop);
				if shown != follow.share.control(&self.head.stop) {
					out.push(Change::Stop(shown));
				}
			}
			Change::Open(entry) => {
				out.push(Change::Open(Box::new(shown_entry(entry, follow))));
				if brief {
					// The new entry is the newest, so the one that was goes,
					// unless it is still the last one marked as outline. An
					// entry marked so takes that place from the one before.
					let leaves = |at: &usize| entry.outlined || !self.entries[*at].outlined;
					let left = self.brief().into_iter().flatten().filter(leaves);
					out.extend(left.map(|at| Change::Forget {
						id: self.entries[at].id,
					}));
				}
			}
			Change::Append { id, .. } | Change::Trim { id } => {
				if let Some((entry, true)) = held(*id)
					&& matches!(entry.content, Content::Body(_))
				{
					out.push(change.clone());
				}
			}
			Change::Rewrite { id, body } => {
				if let Some((_, true)) = held(*id) {
					out.push(Change::Rewrite {
						id: *id,
						body: shown_body(body, follow),
					});
				}
			}
			Change::Retitle { id, .. } | Change::Move { id, .. } => {
				if held(*id).is_some() {
					out.push(change.clone());
				}
			}
			Change::Settle { id, status, at, .. } => match held(*id) {
				Some((_, true)) => out.push(change.clone()),
				// The copy holds no prompt to answer, so it sees the status.
				Some((_, false)) => out.push(Change::Move {
					id: *id,
					status: *status,
					at: *at,
				}),
				None => {}
			},
			Change::Forget { .. } => {
				// A source forgets nothing a brief follower holds, and that
				// follower's count of entries gone already covers the rest.
				if !brief {
					out.push(change.clone());
				}
			}
		}
	}
}
