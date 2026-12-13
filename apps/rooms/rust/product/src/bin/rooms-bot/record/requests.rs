//! The requests a turn's transcript holds open: a question for the asker or
//! an approval for the operator. Each opens as a request entry whose control
//! has a number of its own, and settles once, when the harness says it did.
//! While any request waits, the turn's progress is waiting, and it works
//! again once the last one settles.
use super::{OPERATE, Record, label::Label, text};
use crate::bot::harness::{Ask, Asking};
use rooms_application::{
	live::{
		Held,
		share::Control,
		transcript::{Answer, Body, Change, Content, Entry, EntryId, Progress, Request, Status},
	},
	word::Word,
};

/// A request waiting in the transcript, by the harness's key for it.
pub(super) struct Waiting {
	key: String,
	entry: EntryId,
	control: Held,
	asking: Asking,
	/// Whether a reader answered it, so it takes no second answer while the
	/// harness settles it.
	answered: bool,
}

impl Record {
	/// Open the request `key` names as an entry with its own control. The
	/// runner checks that the record can take an answer before it waits.
	pub(super) fn ask(&mut self, key: String, ask: Ask, at: u64) {
		let (Some(word), Some(control)) = (Word::new(OPERATE), self.reserve()) else {
			return;
		};
		let asking = ask.asking;
		let label = match asking {
			Asking::Question => Label::Question,
			Asking::Approval => Label::Approval,
		};
		self.end_run(at);
		let title = text::title(&ask.prompt).text;
		let body = Body::Request(Request {
			prompt: ask.prompt,
			choices: ask.choices,
			free_text: ask.free_text,
			answer: None,
			control: Some(Control {
				word,
				reference: control,
			}),
		});
		if let Some(entry) = self.open(label, title, body, Status::Active, asking == Asking::Question, at) {
			self.waiting.push(Waiting {
				key,
				entry,
				control,
				asking,
				answered: false,
			});
			self.mark_waiting();
		}
	}

	/// Fold a disclosure into an opening that has yet to leave the feed.
	/// The caller also sets the queued opening's title before sending it.
	pub fn retitle_unpublished_request(&mut self, id: EntryId, title: &str) -> bool {
		match self.source.change(
			Change::Retitle {
				id,
				title: title.into(),
			},
			&mut Vec::new(),
		) {
			Ok(()) => true,
			Err(refusal) => {
				self.unplaced.refuse(refusal);
				false
			}
		}
	}

	/// The opening of a request that ended before it could be published
	/// carries its final state from the first change the reader sees.
	pub fn finish_unpublished_request(&mut self, id: EntryId, at: u64) -> Option<Entry> {
		if let Some(position) = self.waiting.iter().position(|waiting| waiting.entry == id) {
			self.waiting.remove(position);
			self.settle_request(id, Status::Declined, Answer::default(), at);
			self.mark_waiting();
		}
		self.pending.fold_settlement(id);
		self.source
			.state()
			.entry(id)
			.filter(|entry| entry.status.settled() && matches!(entry.content, Content::Body(Body::Request(_))))
			.cloned()
	}

	/// Settle the request `key` names: done with `answer`, or declined with
	/// none.
	pub(super) fn settled(&mut self, key: &str, answer: Option<Answer>, at: u64) {
		let status = if answer.is_some() {
			Status::Done
		} else {
			Status::Declined
		};
		self.finish_request(key, status, answer.unwrap_or_default(), at);
	}

	pub(super) fn answer_unconfirmed(&mut self, key: &str, at: u64) {
		self.finish_request(key, Status::Failed, Answer::default(), at);
	}

	fn finish_request(&mut self, key: &str, status: Status, answer: Answer, at: u64) {
		let Some(place) = self.waiting.iter().position(|waiting| waiting.key == key) else {
			return;
		};
		let waiting = self.waiting.remove(place);
		self.settle_request(waiting.entry, status, answer, at);
		self.mark_waiting();
	}

	/// Say in the head whether the turn waits on a person: while a request
	/// is open, and not once the last one settles. A turn that is idle or
	/// closed keeps its progress.
	pub(super) fn mark_waiting(&mut self) {
		let progress = self.source.state().head().progress;
		let wanted = if self.waiting.is_empty() {
			Progress::Working
		} else {
			Progress::Waiting
		};
		if matches!(progress, Progress::Working | Progress::Waiting) && progress != wanted {
			self.apply(Change::Progress(wanted));
		}
	}

	fn settle_request(&mut self, id: EntryId, status: Status, answer: Answer, at: u64) {
		self.apply(Change::Settle { id, answer, status, at });
	}

	/// Decline every request still waiting, as a turn whose work ended does.
	pub(super) fn decline_waiting(&mut self, at: u64) {
		for waiting in std::mem::take(&mut self.waiting) {
			self.settle_request(waiting.entry, Status::Declined, Answer::default(), at);
		}
	}

	/// The waiting request whose control is numbered `control`, as the
	/// harness's key for it and what the transcript shows. None once it
	/// settled or a reader answered it.
	pub fn request(&self, control: Held) -> Option<(&str, &Request)> {
		let waiting = self.waiting.iter().find(|waiting| waiting.control == control)?;
		self.open_request(waiting)
			.map(|request| (waiting.key.as_str(), request))
	}

	pub fn accepts_answer_to(&self, key: &str) -> bool {
		self.waiting
			.iter()
			.rfind(|waiting| waiting.key == key)
			.is_some_and(|waiting| self.open_request(waiting).is_some())
	}

	fn open_request(&self, waiting: &Waiting) -> Option<&Request> {
		if waiting.answered {
			return None;
		}
		let entry = self.source.state().entry(waiting.entry)?;
		match &entry.content {
			Content::Body(Body::Request(request)) => Some(request),
			_ => None,
		}
	}

	/// The control of the request the step numbered `entry` asks while it
	/// waits, and whose answer it waits for. Every reader's copy numbers the
	/// steps, and only the operator's shows the control.
	pub fn waiting_on(&self, entry: EntryId) -> Option<(Held, Asking)> {
		self.waiting
			.iter()
			.find(|waiting| waiting.entry == entry)
			.map(|waiting| (waiting.control, waiting.asking))
	}

	/// Mark the request whose control is numbered `control` answered.
	pub fn answered(&mut self, control: Held) {
		if let Some(waiting) = self.waiting.iter_mut().find(|waiting| waiting.control == control) {
			waiting.answered = true;
		}
	}
}
