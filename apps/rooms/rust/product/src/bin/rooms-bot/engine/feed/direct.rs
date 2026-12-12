//! The private continuation of the first answerable question in a direct turn.
use super::{Feed, HOSTING_DEADLINE, within};
use crate::bot::{
	classify::Asker,
	engine::continuation::{Issuer, Redemption, Refusal, Verification, Verifier},
	error::Error,
	harness::Asking,
	ledger::{Asked, TurnId},
	rooms::{ConversationId, DirectRetirement, Kind, Rooms, RoomsError, Scope, Transcript, TranscriptChange},
};
use rooms_application::{content::session::records::continuation::Secret, live::Held, room::message::LineId};
use rooms_glowcap::client::direct::continuation::{Offer, Redemption as RequestedMove, Settlement};
use sha2::{Digest, Sha256};
use std::num::NonZeroU64;
use tokio::{
	sync::{mpsc, oneshot},
	time::Instant,
};

const MOVES_WAITING: usize = 8;
mod publication;

struct Origin {
	scope: Scope,
	prompt: LineId,
}

#[derive(Default)]
enum ActsOn {
	#[default]
	Original,
	Moved(Scope, NonZeroU64),
	Lost,
}

struct Question {
	token: [u8; 32],
	key: String,
	control: Held,
	issuer: Issuer,
}

struct Retirement {
	scope: Scope,
	turn: [u8; 32],
	after_run: bool,
}

#[derive(Default)]
pub(super) struct State {
	origin: Option<Origin>,
	issued: bool,
	acts_on: ActsOn,
	question: Option<Question>,
	incoming: Option<mpsc::Sender<DirectCommand>>,
	offer: Option<Offer>,
	/// The first request whose control awaits the private offer's outcome.
	publication: Option<(Held, Instant)>,
	/// Retirement follows the exact offer call so its registration cannot overtake cleanup.
	offering: bool,
	retiring: Option<Retirement>,
}

impl State {
	pub(super) fn from_asked(asked: &Asked) -> Self {
		let origin = asked.triggers.first().and_then(|trigger| {
			let scope = trigger.scope.as_ref()?;
			(asked.kind == Kind::Direct && scope.kind() == Kind::Direct && scope.valid()).then_some(())?;
			Some(Origin {
				scope: scope.clone(),
				prompt: LineId::new(trigger.said.as_ref()?.id())?,
			})
		});
		Self {
			origin,
			..Self::default()
		}
	}

	pub(super) fn original(&self) -> bool {
		matches!(self.acts_on, ActsOn::Original)
	}

	pub(super) fn acts_in(&self, original: &ConversationId, heard: &ConversationId) -> bool {
		match &self.acts_on {
			ActsOn::Original => original == heard,
			ActsOn::Moved(scope, _) => scope.conversation() == heard.as_str(),
			ActsOn::Lost => false,
		}
	}

	pub(super) fn asked_by(&self, asker: Asker<'_>) -> Option<bool> {
		match &self.acts_on {
			ActsOn::Original => None,
			ActsOn::Moved(scope, _) => Some(asker.scope == Some(scope) && asker.from.is_none()),
			ActsOn::Lost => Some(false),
		}
	}

	fn retire(&mut self, keep_watch: bool) -> bool {
		let Some(question) = self.question.take() else {
			return false;
		};
		// Once the pump took the offer, it may have registered the token.
		if self.offer.take().is_none() {
			let destination = match &self.acts_on {
				ActsOn::Moved(scope, _) => Some(scope),
				ActsOn::Original | ActsOn::Lost => self.origin.as_ref().map(|origin| &origin.scope),
			};
			self.retiring = destination.map(|scope| Retirement {
				scope: scope.clone(),
				turn: question.token,
				// The exact replacement can open its already committed watch.
				// Removing the question prevents any further redemption.
				after_run: keep_watch && matches!(self.acts_on, ActsOn::Moved(..)),
			});
		}
		true
	}

	fn take_retirement(&mut self) -> Option<Retirement> {
		if self.offering || self.retiring.as_ref()?.after_run {
			return None;
		}
		self.retiring.take()
	}
}

/// A full mailbox gives no evidence about the disposition of a staged attempt.
#[derive(Debug, PartialEq, Eq)]
pub enum DirectEnqueueError {
	Retired,
	Busy,
}

/// A refusal gives no authority to discard a staged attempt in private custody.
#[derive(Debug, PartialEq, Eq)]
pub struct DirectRefused;

type DirectReceipt = Result<Settlement, DirectRefused>;

pub struct DirectCommand {
	verify: bool,
	request: RequestedMove,
	destination: Scope,
	receipt: oneshot::Sender<DirectReceipt>,
}

/// The running invocation alone can apply a private move. Dropping it closes
/// its mailbox and retires its question before another invocation can open.
pub struct DirectRun<'a> {
	feed: &'a Feed,
	incoming: mpsc::Receiver<DirectCommand>,
	save_reply_route: Box<dyn Fn(TurnId, Scope) -> Result<(), Error> + 'a>,
}

impl Feed {
	pub fn direct_run<'a>(
		&'a self,
		save_reply_route: impl Fn(TurnId, Scope) -> Result<(), Error> + 'a,
	) -> Option<DirectRun<'a>> {
		let mut state = self.direct.borrow_mut();
		if state.origin.is_none() || state.issued {
			return None;
		}
		let (send, incoming) = mpsc::channel(MOVES_WAITING);
		state.incoming = Some(send);
		Some(DirectRun {
			feed: self,
			incoming,
			save_reply_route: Box::new(save_reply_route),
		})
	}

	pub fn direct_command(
		&self,
		verify: bool,
		request: RequestedMove,
		destination: Scope,
	) -> Result<oneshot::Receiver<DirectReceipt>, DirectEnqueueError> {
		let state = self.direct.borrow();
		if !state
			.question
			.as_ref()
			.is_some_and(|question| question.token == request.turn)
		{
			return Err(DirectEnqueueError::Retired);
		}
		let incoming = state.incoming.as_ref().ok_or(DirectEnqueueError::Retired)?;
		let (receipt, done) = oneshot::channel();
		incoming
			.try_send(DirectCommand {
				verify,
				request,
				destination,
				receipt,
			})
			.map_err(|error| match error {
				mpsc::error::TrySendError::Full(_) => DirectEnqueueError::Busy,
				mpsc::error::TrySendError::Closed(_) => DirectEnqueueError::Retired,
			})?;
		Ok(done)
	}

	pub fn direct_recipient(&self, scope: &Scope, generation: NonZeroU64) -> bool {
		let state = self.direct.borrow();
		state.question.as_ref().is_some_and(|question| {
			Instant::now().into_std() < question.issuer.deadline() && self.direct_question_waits(question)
		}) && matches!(&state.acts_on, ActsOn::Moved(current, at) if scope == current && generation == *at)
	}

	/// Clear the original session before handing the replacement a watch.
	pub(in crate::bot::engine) async fn detach_thread<R: Rooms>(&self, rooms: &R) -> Result<(), RoomsError> {
		self.inner.borrow_mut().record.detach_thread();
		self.send_thread(rooms, &TranscriptChange::Within(None)).await
	}

	/// A queued original link is obsolete after a move. A write already in
	/// flight settles before the replacement can clear it.
	pub(super) async fn send_thread<R: Rooms>(&self, rooms: &R, change: &TranscriptChange) -> Result<(), RoomsError> {
		let _order = self.thread_write.lock().await;
		let adding = matches!(change, TranscriptChange::Within(Some(_)));
		if adding && !self.direct.borrow().original() {
			return Ok(());
		}
		let sent = within(HOSTING_DEADLINE, rooms.change::<Transcript>(self.handle, change)).await;
		if adding && !self.direct.borrow().original() {
			// The continuation owns the clear and reports its own failure.
			return Ok(());
		}
		sent
	}

	pub fn direct_authority_lost(&self) -> bool {
		matches!(self.direct.borrow().acts_on, ActsOn::Lost)
	}

	fn direct_question_waits(&self, question: &Question) -> bool {
		!*self.called_off.borrow()
			&& self.feeding()
			&& self
				.inner
				.borrow()
				.record
				.request(question.control)
				.is_some_and(|(key, _)| key == question.key)
	}

	pub(super) fn retire_direct_offer<R: Rooms>(&self, rooms: &R) {
		let retired = self.direct.borrow_mut().take_retirement();
		if let Some(Retirement { scope, turn, .. }) = retired
			&& rooms
				.queue_direct_retirement(DirectRetirement {
					handle: self.handle,
					scope,
					turn,
				})
				.is_err()
		{
			self.log.line(&format!(
				"turn {}: could not queue direct continuation retirement",
				self.id.0
			));
		}
	}
}

impl DirectRun<'_> {
	pub fn opened(&self, key: &str, now: Instant, hard: Instant) {
		let mut state = self.feed.direct.borrow_mut();
		let Some(origin) = state.origin.as_ref().filter(|_| !state.issued) else {
			return;
		};
		let question = {
			let inner = self.feed.inner.borrow();
			let record = &inner.record;
			record.transcript().entries().last().and_then(|entry| {
				let (control, asking) = record.waiting_on(entry.id)?;
				(asking == Asking::Question && record.request(control).is_some_and(|(asked, _)| asked == key))
					.then_some(control)
			})
		};
		let Some(control) = question else {
			return;
		};
		let (scope, prompt) = (origin.scope.clone(), origin.prompt);
		state.issued = true;
		state.publication = Some((control, hard));
		let mut random = [[0; 32]; 2];
		if rooms_platform::entropy::fill(random.as_flattened_mut()).is_err() {
			self.feed.log.line(&format!(
				"turn {}: could not mint a direct continuation",
				self.feed.id.0
			));
			return;
		}
		let [token, secret] = random;
		let Some(secret) = Secret::new(secret) else {
			return;
		};
		let Some(issuer) = Issuer::new(self.feed.id, scope, verifier(&secret), now.into_std(), hard.into_std()) else {
			return;
		};
		state.offer = Some(Offer {
			prompt,
			turn: token,
			secret,
		});
		state.question = Some(Question {
			token,
			key: key.to_owned(),
			control,
			issuer,
		});
		self.feed.news.notify_one();
	}

	pub async fn next(run: Option<&mut Self>) -> DirectCommand {
		if let Some(run) = run
			&& let Some(command) = run.incoming.recv().await
		{
			return command;
		}
		std::future::pending().await
	}

	pub fn retire_if(&self, waiting: impl FnOnce(&str) -> bool) {
		let mut state = self.feed.direct.borrow_mut();
		if state
			.question
			.as_ref()
			.is_some_and(|question| !waiting(&question.key) || !self.feed.direct_question_waits(question))
			&& state.retire(true)
		{
			self.feed.news.notify_one();
		}
	}

	/// Check the runner's exact live wait and the Feed's answer claim in the
	/// same synchronous section as replacing authority and saving the reply route.
	pub fn settle(&self, command: DirectCommand, now: Instant, waiting: impl FnOnce(&str) -> bool) -> bool {
		let DirectCommand {
			verify,
			request,
			destination,
			receipt,
		} = command;
		self.retire_if(waiting);
		let result = self.apply(verify, request, destination, now);
		let _ = receipt.send(result);
		self.feed.direct_authority_lost()
	}

	fn apply(&self, verify: bool, request: RequestedMove, destination: Scope, now: Instant) -> DirectReceipt {
		let mut state = self.feed.direct.borrow_mut();
		let bound = state
			.origin
			.as_ref()
			.is_some_and(|origin| origin.scope.same_grant(&destination));
		let Some(question) = state
			.question
			.as_mut()
			.filter(|question| question.token == request.turn)
		else {
			return Ok(Settlement::Retired);
		};
		if !bound || destination.kind() != Kind::Direct || !destination.valid() {
			return Err(DirectRefused);
		}
		let now = now.into_std();
		let predecessor = verifier(&request.predecessor);
		let successor = verifier(&request.successor);
		if verify {
			return match question.issuer.verify(now, request.attempt, predecessor, successor) {
				Verification::Committed(generation) => Ok(Settlement::Accepted(generation)),
				Verification::CannotCommit(generation) => Ok(Settlement::CannotCommit(generation)),
				Verification::Refused(Refusal::Closed) => Ok(Settlement::Retired),
				Verification::Refused(_) => Err(DirectRefused),
			};
		}
		match question
			.issuer
			.redeem(now, request.attempt, destination.clone(), predecessor, successor)
		{
			Redemption::Committed {
				generation,
				replayed: true,
			} => Ok(Settlement::Accepted(generation)),
			Redemption::Committed {
				generation,
				replayed: false,
			} => {
				if let Err(error) = (self.save_reply_route)(question.issuer.turn(), destination.clone()) {
					self.feed.log.line(&format!(
						"turn {}: could not record replacement reply route: {error}",
						self.feed.id.0
					));
					state.acts_on = ActsOn::Lost;
					state.retire(false);
					self.feed.news.notify_one();
					return Ok(Settlement::Retired);
				}
				state.acts_on = ActsOn::Moved(destination, generation);
				Ok(Settlement::Accepted(generation))
			}
			Redemption::Refused(Refusal::Closed) => Ok(Settlement::Retired),
			Redemption::Refused(_) => Err(DirectRefused),
		}
	}
}

impl Drop for DirectRun<'_> {
	fn drop(&mut self) {
		let mut state = self.feed.direct.borrow_mut();
		state.incoming = None;
		state.retire(false);
		if let Some(retirement) = &mut state.retiring {
			retirement.after_run = false;
			self.feed.news.notify_one();
		}
	}
}

fn verifier(secret: &Secret) -> Verifier {
	Verifier::from_bytes(Sha256::digest(secret.bytes()).into())
}

#[cfg(test)]
mod tests;
