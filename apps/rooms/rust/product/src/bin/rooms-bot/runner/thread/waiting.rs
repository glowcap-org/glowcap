//! A question can become eligible for early decline after an absence. Only
//! the original seat's fresh confirmation can then shorten the hard wait.
use super::*;
use crate::bot::runner::{AskerPresence, AskerWatch};

const RECONNECT_GRACE: Duration = Duration::from_secs(60);

struct Request {
	key: String,
	asking: Asking,
	operator_only: bool,
	hard: Instant,
	away_until: Option<Instant>,
}

#[derive(Default)]
pub(super) struct Requests {
	waiting: Vec<Request>,
	presence: AskerPresence,
	checking: Option<(u64, Instant, oneshot::Receiver<AskerPresence>)>,
	reported_absence: bool,
}

impl Requests {
	pub(super) fn pending(&self) -> bool {
		!self.waiting.is_empty()
	}

	pub(super) fn open(
		&mut self,
		key: String,
		asking: Asking,
		operator_only: bool,
		now: Instant,
		wait: Duration,
	) -> bool {
		let away_until = self.away_until(asking, now);
		let first_absent = away_until.is_some() && !self.waiting.iter().any(|request| request.away_until.is_some());
		self.waiting.push(Request {
			key,
			asking,
			operator_only,
			hard: now + wait,
			away_until,
		});
		self.reported_absence |= first_absent;
		first_absent
	}

	fn away_until(&self, asking: Asking, now: Instant) -> Option<Instant> {
		(asking == Asking::Question && matches!(self.presence, AskerPresence::Offline(_)))
			.then(|| now + RECONNECT_GRACE)
	}

	pub(super) fn question(&self) -> bool {
		self.waiting.iter().any(|request| request.asking == Asking::Question)
	}

	pub(super) fn can_move(&self, key: &str, now: Instant) -> bool {
		self.waiting
			.iter()
			.any(|request| request.key == key && request.asking == Asking::Question && now < request.hard)
	}

	pub(super) fn due(&self) -> Option<Instant> {
		self.waiting
			.iter()
			.map(|request| {
				if self.checking.is_none() {
					request.away_until.map_or(request.hard, |away| away.min(request.hard))
				} else {
					request.hard
				}
			})
			.min()
	}

	pub(super) fn presence(&mut self, state: AskerPresence, now: Instant) -> Option<QuestionStatus> {
		if state == self.presence {
			return None;
		}
		let was_absent = matches!(self.presence, AskerPresence::Offline(_));
		self.presence = state;
		self.checking = None;
		let away_until = self.away_until(Asking::Question, now);
		for request in &mut self.waiting {
			if request.asking == Asking::Question {
				request.away_until = away_until;
			}
		}
		if !self.question() {
			self.reported_absence = false;
			return None;
		}
		match state {
			AskerPresence::Offline(_) => {
				self.reported_absence = true;
				Some(QuestionStatus::WaitingForAsker)
			}
			AskerPresence::Online if self.reported_absence => {
				self.reported_absence = false;
				Some(QuestionStatus::AskerReturned)
			}
			AskerPresence::Unknown if was_absent => Some(QuestionStatus::AskerPresenceUnavailable),
			_ => None,
		}
	}

	pub(super) fn settle(&mut self, key: &str) {
		self.waiting.retain(|request| request.key != key);
	}

	pub(super) fn answer(&mut self, key: &str, now: Instant) -> bool {
		let Some(place) = self
			.waiting
			.iter()
			.position(|request| request.key == key && now < request.hard)
		else {
			return false;
		};
		self.waiting.remove(place);
		true
	}

	pub(super) fn operator_unavailable(&mut self, live: &Live) {
		self.decline(|request| request.operator_only, live);
	}

	fn decline(&mut self, mut expired: impl FnMut(&Request) -> bool, live: &Live) -> bool {
		let mut question = false;
		for request in self.waiting.extract_if(.., |request| expired(request)) {
			question |= request.asking == Asking::Question;
			live.send(Command::Answer((request.key, None), None));
		}
		question
	}

	fn away_at(request: &Request, now: Instant) -> bool {
		request
			.away_until
			.is_some_and(|away| away <= now && away < request.hard)
	}

	pub(super) fn expire(&mut self, now: Instant, live: &Live, asker: Option<&AskerWatch>) -> Option<QuestionStatus> {
		if self.decline(|request| request.hard <= now, live) {
			return Some(QuestionStatus::Expired);
		}
		if self.checking.is_some() || !self.waiting.iter().any(|request| Self::away_at(request, now)) {
			return None;
		}
		if let AskerPresence::Offline(id) = self.presence
			&& let Some(receipt) = asker.and_then(AskerWatch::confirm)
		{
			self.checking = Some((id, now, receipt));
			None
		} else {
			self.presence(AskerPresence::Unknown, now)
		}
	}

	pub(super) async fn confirmation(&mut self) -> (u64, Instant, AskerPresence) {
		match &mut self.checking {
			Some((id, started, receipt)) => (*id, *started, receipt.await.unwrap_or(AskerPresence::Unknown)),
			None => std::future::pending().await,
		}
	}

	pub(super) fn confirmed(
		&mut self,
		(id, started, state): (u64, Instant, AskerPresence),
		now: Instant,
		live: &Live,
	) -> Option<QuestionStatus> {
		self.checking = None;
		if state != AskerPresence::Offline(id) {
			return self.presence(state, now);
		}
		self.decline(|request| Self::away_at(request, started), live)
			.then_some(QuestionStatus::AskerDidNotReturn)
	}
}
