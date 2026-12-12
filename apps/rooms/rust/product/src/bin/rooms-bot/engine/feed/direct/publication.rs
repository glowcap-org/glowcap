//! The first direct Answer control follows the private continuation offer.
use super::{ActsOn, Feed, Offer, Rooms, RoomsError, TranscriptChange, within};
use crate::bot::{engine::feed::Inner, record::Out, rooms::RoomsErrorKind};
use rooms_application::live::{
	Held,
	transcript::{Answer, Body, Content, Entry, Status},
};
use std::{future::Future, time::Duration};
use tokio::{
	sync::Notify,
	time::{Instant, sleep_until},
};

pub(super) const OFFER_RETRY_DELAY: Duration = Duration::from_millis(300);
const OFFER_BUDGET: Duration = Duration::from_secs(1);
const FIRST_OFFER_BOUND: Duration = Duration::from_millis(500);
const RECOVERY_UNCONFIRMED: &str = "Rooms could not confirm recovery. You can still answer here.";

impl Feed {
	/// The pump sends preceding changes before this specific opening. The title
	/// and the control leave together when the offer's receipt is uncertain.
	pub(in crate::bot::engine::feed) async fn publish_direct_question<R: Rooms>(
		&self,
		rooms: &R,
		out: &mut Out,
		ended: &Notify,
	) {
		let Some((entry, control, hard)) = self.take_direct_publication(out) else {
			return;
		};
		let offered = self.send_direct_offer(rooms, ended).await;
		let mut inner = self.inner.borrow_mut();
		if self.over.get()
			|| *self.called_off.borrow()
			|| Instant::now() >= hard
			|| inner.record.request(control).is_none()
			|| matches!(self.direct.borrow().acts_on, ActsOn::Lost)
		{
			self.finish_direct_question(&mut inner, entry);
			return;
		}
		// A replacement can already have proved receipt by redeeming the
		// offer even when the send did not return its acknowledgement.
		let moved = matches!(self.direct.borrow().acts_on, ActsOn::Moved(..));
		if moved || matches!(offered, Some(Ok(()))) {
			return;
		}
		if let Some(Err(error)) = offered {
			self.log.line(&format!(
				"turn {}: the direct continuation offer went unacknowledged: {error}",
				self.id.0
			));
		}
		if inner.record.retitle_unpublished_request(entry.id, RECOVERY_UNCONFIRMED) {
			entry.title = RECOVERY_UNCONFIRMED.into();
		} else {
			self.finish_direct_question(&mut inner, entry);
		}
	}

	/// A run that ended before reaching the question leaves its history,
	/// without temporarily opening an answer on the way to closing it.
	pub(in crate::bot::engine::feed) fn withhold_unpublished_direct_question(&self, out: &mut Out) {
		if let Some((entry, _, _)) = self.take_direct_publication(out) {
			self.finish_direct_question(&mut self.inner.borrow_mut(), entry);
		}
	}

	fn finish_direct_question(&self, inner: &mut Inner, entry: &mut Entry) {
		let at = self.at();
		inner.queue.retain(|out| !out.settles(entry.id));
		if let Some(settled) = inner.record.finish_unpublished_request(entry.id, at) {
			*entry = settled;
		} else if let Content::Body(Body::Request(request)) = &mut entry.content {
			// The record may have already discarded an older settled entry.
			entry.status = Status::Declined;
			entry.ended = Some(at);
			request.answer = Some(Answer::default());
			request.control = None;
		}
	}

	fn take_direct_publication<'a>(&self, out: &'a mut Out) -> Option<(&'a mut Entry, Held, Instant)> {
		let Out::Own(TranscriptChange::Open(entry)) = out else {
			return None;
		};
		let Content::Body(Body::Request(request)) = &mut entry.content else {
			return None;
		};
		let control = request.control.as_ref()?.reference;
		let mut state = self.direct.borrow_mut();
		let (waiting, hard) = state.publication?;
		if control != waiting {
			return None;
		}
		state.publication = None;
		Some((entry, control, hard))
	}

	async fn send_direct_offer<R: Rooms>(&self, rooms: &R, ended: &Notify) -> Option<Result<(), RoomsError>> {
		let (offer, scope) = {
			let mut state = self.direct.borrow_mut();
			let offer = state.offer.take()?;
			(offer, state.origin.as_ref()?.scope.clone())
		};
		// The reciprocal inbox is optional. Keep most of the remaining
		// question window for posting and using Answer on the original card.
		let now = Instant::now();
		let budget = (self.offer_deadline(&offer)?.saturating_duration_since(now) / 4).min(OFFER_BUDGET);
		let until = now + budget;
		let send = || rooms.offer_direct_continuation(&scope, self.handle, &offer);
		let first = self
			.try_direct_offer(&offer, now + budget.min(FIRST_OFFER_BOUND), send())
			.await?;
		if let Err(error) = &first
			&& let Some(at) = self.offer_retry_at(&offer, error, Instant::now(), until)
		{
			tokio::select! {
				biased;
				() = ended.notified() => return None,
				() = sleep_until(at) => {}
			}
			return self.try_direct_offer(&offer, until, send()).await;
		}
		Some(first)
	}

	fn offer_deadline(&self, offer: &Offer) -> Option<Instant> {
		let state = self.direct.borrow();
		let question = state.question.as_ref()?;
		(state.original() && question.token == offer.turn && self.direct_question_waits(question))
			.then(|| Instant::from_std(question.issuer.deadline()))
	}

	pub(super) fn offer_retry_at(
		&self,
		offer: &Offer,
		error: &RoomsError,
		now: Instant,
		until: Instant,
	) -> Option<Instant> {
		if !matches!(error.kind, RoomsErrorKind::Unreachable | RoomsErrorKind::Uncertain) {
			return None;
		}
		let wait = error.retry_after.unwrap_or_default().max(OFFER_RETRY_DELAY);
		let at = now.checked_add(wait)?;
		(at < until.min(self.offer_deadline(offer)?)).then_some(at)
	}

	pub(super) async fn try_direct_offer(
		&self,
		offer: &Offer,
		until: Instant,
		send: impl Future<Output = Result<(), RoomsError>>,
	) -> Option<Result<(), RoomsError>> {
		let left = until
			.min(self.offer_deadline(offer)?)
			.saturating_duration_since(Instant::now());
		if left.is_zero() {
			return None;
		}
		self.direct.borrow_mut().offering = true;
		let sent = within(left, send).await;
		self.direct.borrow_mut().offering = false;
		Some(sent)
	}
}
