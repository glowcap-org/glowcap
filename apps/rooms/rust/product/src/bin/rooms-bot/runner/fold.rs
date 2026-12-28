//! What the signals of one run add up to, and how the run ended. The fold
//! holds every bound on what a harness says: the size of an answer, the size
//! and form of a session id, and the size of a failure's detail.
use super::{Heard, MAX_ANSWER_BYTES, MAX_SESSION_ID_BYTES, STDERR_TAIL_BYTES, SessionObserver};
use crate::bot::{
	error::Error,
	harness::{Act, FailureKind, Signal, Step, adapter_exit},
};

/// Whether a session id is one the bot stores and hands back on a command line.
pub(super) fn plausible_session(id: &str) -> bool {
	!id.is_empty()
		&& id.len() <= MAX_SESSION_ID_BYTES
		&& !id.starts_with('-')
		&& id.bytes().all(|byte| byte.is_ascii_graphic())
}

/// `text` cut on a character boundary to at most `limit` bytes.
fn cut_to(text: &mut String, limit: usize) -> bool {
	if text.len() <= limit {
		return false;
	}
	text.truncate(text.floor_char_boundary(limit));
	true
}

#[derive(Debug, PartialEq, Eq)]
pub enum Finish {
	Answered(String),
	Failed(FailureKind, String),
	TimedOut,
	/// The harness did not continue the requested session. The answer is unused.
	LostSession(String),
	/// The provider explicitly refused the requested session as missing.
	ResumeMissing(String),
	/// The new shared session could not be stored for later turns.
	SessionNotSaved(String),
	/// The transcript stopped taking answers to the provider's requests.
	RequestsUnavailable,
	/// The bot is shutting down. The turn did not end.
	Cancelled,
	/// A reader called the turn off. The harness's group is ended, and
	/// whatever it had answered is unused.
	CalledOff,
}

/// What the signals of one run add up to.
pub(super) struct Fold {
	/// Whether the agent named its session or took a step of its own. A failure
	/// is neither, and nor is a line of the harness no step fits.
	pub(super) engaged: bool,
	pub(super) session: Option<String>,
	text: String,
	pub(super) answer: Option<String>,
	failure: Option<(FailureKind, String)>,
	missing_session: Option<String>,
	/// A failure followed an answer. The words said after that answer are
	/// unanswered, so the turn fails whatever the harness answers next.
	withdrawn: bool,
	pub(super) notes: Vec<String>,
}

impl Fold {
	/// Nothing yet.
	pub(super) fn new() -> Self {
		Self {
			engaged: false,
			session: None,
			text: String::new(),
			answer: None,
			failure: None,
			missing_session: None,
			withdrawn: false,
			notes: Vec::new(),
		}
	}

	pub(super) fn note(&mut self, note: &str) {
		if !self.notes.iter().any(|kept| kept == note) {
			self.notes.push(note.to_owned());
		}
	}

	/// `text` cut to `room` bytes, noting the cut once.
	fn bounded(&mut self, mut text: String, room: usize) -> String {
		if cut_to(&mut text, room) {
			self.note("the harness's answer was cut to the size a reply can post");
		}
		text
	}

	/// What a run reports beside how it finished: whether the agent was
	/// heard, its session, and the notes.
	pub(super) fn heard(self) -> (Heard, Option<String>, Vec<String>) {
		let heard = if self.engaged { Heard::Engaged } else { Heard::Silent };
		(heard, self.session, self.notes)
	}

	/// The run ended with something said to the harness unanswered, so what
	/// it answered before then is not the turn's answer.
	pub(super) fn cut_short(&mut self) {
		self.answer = None;
		self.text.clear();
		self.note("the harness ended before it answered everything said to it");
	}

	pub(super) fn apply(&mut self, signal: &Signal) {
		self.engaged |= match signal {
			Signal::Failure(..)
			| Signal::ResumeMissing { .. }
			| Signal::Working
			| Signal::Thread(_)
			| Signal::SetAnswer { .. }
			| Signal::Chosen { .. } => false,
			Signal::Session(id) => plausible_session(id),
			Signal::Step(Step {
				act: Act::Raw { .. } | Act::Unrestored { .. },
				..
			}) => false,
			Signal::Step(_) | Signal::Final(_) => true,
		};
		match signal {
			Signal::Session(id) if plausible_session(id) => self.session = Some(id.clone()),
			Signal::Session(_) => self.note("the harness named a session id the bot does not accept"),
			// A subagent's prose is its own and never the turn's answer.
			Signal::Step(Step {
				within: None,
				act: Act::Prose(text),
			}) => {
				let text = self.bounded(text.clone(), MAX_ANSWER_BYTES.saturating_sub(self.text.len()));
				self.text.push_str(&text);
			}
			Signal::Step(_)
			| Signal::Working
			| Signal::Thread(_)
			| Signal::SetAnswer { .. }
			| Signal::Chosen { .. } => {}
			Signal::Final(_) if self.withdrawn => {}
			Signal::Final(answer) => {
				// A harness that answers again, after a message said late, adds
				// to its answer after a blank line.
				let mut whole = self.answer.take().unwrap_or_default();
				let gap = if whole.is_empty() || answer.is_empty() {
					""
				} else {
					"\n\n"
				};
				let more = self.bounded(format!("{gap}{answer}"), MAX_ANSWER_BYTES.saturating_sub(whole.len()));
				whole.push_str(&more);
				self.answer = Some(whole);
			}
			Signal::Failure(kind, detail) => self.fail(*kind, detail),
			Signal::ResumeMissing { session, detail } => {
				if plausible_session(session) {
					self.missing_session = Some(session.clone());
				}
				self.fail(FailureKind::Crash, detail);
			}
		}
	}

	fn fail(&mut self, kind: FailureKind, detail: &str) {
		// A failure after an answer leaves later words unanswered.
		if self.answer.take().is_some() {
			self.withdrawn = true;
			self.failure = None;
		}
		let mut detail = detail.to_owned();
		cut_to(&mut detail, STDERR_TAIL_BYTES);
		self.failure.get_or_insert((kind, detail));
	}

	/// Tell the session's owner as soon as the runner accepts its id.
	pub(super) fn observe(&mut self, signal: &Signal, opened: &mut SessionObserver<'_>) -> Result<(), Error> {
		self.apply(signal);
		if let Signal::Session(id) = signal
			&& let Some(save) = opened.take()
		{
			if self.session.as_ref() != Some(id) {
				return Err(Error::Config(
					"the provider returned a session ID the bot cannot save".into(),
				));
			}
			save(id)?;
		}
		Ok(())
	}
}

/// An explicit, valid ID different from the one this run is using.
pub(super) fn session_mismatch(asked: Option<&str>, reported: Option<&str>) -> Option<String> {
	match (asked, reported) {
		(Some(asked), Some(reported)) if asked != reported && plausible_session(reported) => {
			Some(format!("expected session {asked} but the harness reported {reported}"))
		}
		_ => None,
	}
}

/// How a run that read its last line ended, from what it said and how it
/// exited. The finish takes the answer or the failure out of `fold`.
pub(super) fn decide(fold: &mut Fold, code: Option<i32>, tail: &str, asked: Option<&str>) -> Finish {
	if let Some(detail) = session_mismatch(asked, fold.session.as_deref()) {
		return Finish::LostSession(detail);
	}
	if let Some(asked) = asked
		&& fold.session.is_none()
		&& fold.missing_session.as_deref() == Some(asked)
	{
		return Finish::ResumeMissing(format!("the provider could not find session {asked}"));
	}
	if let Some(answer) = fold.answer.take() {
		return Finish::Answered(answer);
	}
	if let Some((kind, detail)) = fold.failure.take() {
		return Finish::Failed(kind, detail);
	}
	if let Some((kind, detail)) = adapter_exit(code, tail) {
		return Finish::Failed(kind, detail);
	}
	if code == Some(0) && !fold.text.trim().is_empty() {
		return Finish::Answered(std::mem::take(&mut fold.text));
	}
	let detail = match code {
		Some(0) => "the harness ended without an answer".to_owned(),
		Some(code) => format!("the agent exited with status {code} and no answer"),
		None => "the agent was ended by a signal and gave no answer".to_owned(),
	};
	Finish::Failed(FailureKind::Crash, detail)
}

#[cfg(test)]
mod tests;
