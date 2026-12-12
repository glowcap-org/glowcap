//! A turn's record shown to readers while the agent works. The feed is the
//! record of a turn and the handles of the transcripts the session hosts for
//! it: the turn's, and each subagent's opened under it. The record queues what
//! each step adds, and one pump sends it in order, one call at a time, beside
//! the harness run.
//!
//! A turn never fails, waits, or answers late for its record. Every call is
//! bounded, a failed call stops the feed once and the turn goes on, and no
//! send is cancelled in flight: the pump is joined with the run, a run that
//! ends waits only for the call the pump has open, and what is still queued
//! goes with the close after the answer, under the same rule, as do the end
//! of the answer the record held back and the closes.
//!
//! A failed call is not tried again. The session may have applied it before
//! it failed, and a change sent twice is a second change, so the host's copy
//! and the record would part. The feed takes no more steps instead, and
//! closes the transcript as lost at the end, so a reader sees the turn
//! stopped being followed and never a turn still working or one that
//! finished.
use super::{Env, deliver::within};
use crate::bot::runner::{AnswerDelivery, Answering, RequestedAnswer};
use crate::bot::{
	harness::{Asking, Step},
	ledger::TurnId,
	record::{Out, Record, STOP},
	rooms::{ConversationId, Handle, LineLink, Rooms, RoomsError, Scope, Transcript, TranscriptChange},
	store::Log,
};
use rooms_application::{
	live::{
		Held,
		transcript::{Ending, EntryId, Progress, Reply},
	},
	room::line_ref::LineRef,
};
use std::{
	cell::{Cell, RefCell},
	collections::VecDeque,
	future::Future,
	rc::Rc,
	time::Duration,
};
use tokio::{
	sync::{Mutex, Notify, mpsc, oneshot, watch},
	time::Instant,
};

pub use direct::{DirectEnqueueError, DirectRun};
pub use ending::{after_command, end_running, ends_with, finish};
pub use opening::open;
pub(super) use opening::shown;

/// How long one call that hosts or changes the transcript may take. A turn
/// waits no longer than this for its record, whatever the session does.
pub const HOSTING_DEADLINE: Duration = Duration::from_secs(5);

/// How long the opening waits for the agent line to settle before the agent
/// starts anyway. The line settles later, in delivery.
const OPENING_BOUND: Duration = Duration::from_secs(5);

/// Where a feed is in its life. It sends what the record holds while it
/// feeds, stops once when a call fails, and closes once.
enum Lifecycle {
	/// Taking steps and sending them. `end` is how the turn ended once that
	/// is known, which the close tells the record. It is set by the turn's
	/// failure, its decline, or its stop, and the first of the failure and
	/// the decline is the one the record shows.
	Feeding {
		end: Option<Ending>,
	},
	/// A call failed with this cause. Nothing more is taken or sent until the
	/// close.
	Stopped {
		cause: String,
	},
	/// The turn ended done and a command it left running still runs. The
	/// record is idle and holds the stop, which stops every such command.
	/// `end` is stopped once a reader stops them, and the record closes with
	/// it, or done, when the turn's last command ends.
	Idle {
		end: Option<Ending>,
	},
	Closed,
}

struct Inner {
	record: Record,
	state: Lifecycle,
	/// What was taken from the record and not yet sent, oldest first.
	queue: VecDeque<Out>,
	/// The subagents' transcripts opened under the turn's and not yet closed,
	/// by their numbers. The record keeps a bounded count running.
	opened: Vec<(Held, Handle)>,
}

pub struct Feed {
	inner: RefCell<Inner>,
	handle: Handle,
	/// The link every reader of the turn's agent line follows to the record.
	link: LineLink,
	conversation: ConversationId,
	kind: crate::bot::rooms::Kind,
	askers: Vec<Asker>,
	id: TurnId,
	log: Log,
	began: Instant,
	/// Whether the harness sends prose in pieces.
	delta: bool,
	news: Notify,
	/// Whether the run the pump is joined with has ended.
	over: Cell<bool>,
	/// Holds true once a reader called the turn off.
	called_off: watch::Sender<bool>,
	/// Which of the harness's requests the line's share lets a reader answer,
	/// and the operator's reference once it lists the turn.
	answering: Cell<Answering>,
	/// What readers answered, for the run that waits on the requests.
	replied: RefCell<Option<mpsc::Sender<RequestedAnswer>>>,
	direct: RefCell<direct::State>,
	/// Order the original thread link with a direct continuation clearing it.
	thread_write: Mutex<()>,
}

/// The sender and route named by an admitted line that asked this turn.
struct Asker {
	scope: Option<Scope>,
	from: Option<String>,
	author: Option<rooms_application::room::author::Author>,
}

impl Asker {
	fn borrowed(&self) -> crate::bot::classify::Asker<'_> {
		crate::bot::classify::Asker {
			scope: self.scope.as_ref(),
			from: self.from.as_deref(),
			author: self.author,
		}
	}
}

/// Refuses an answer to a request that already settled.
pub const SETTLED: &str = "The request was already settled.";
/// Refuses an answer the request does not offer.
const REPLY_QUEUE_FULL: &str = "The agent has too many answers waiting. Try again.";
pub const NOT_OFFERED: &str = "The request does not offer that answer.";
/// How many answers wait for the run to read them. A run reads each as it
/// comes, and every waiting request takes one answer.
const REPLIES: usize = 16;

/// Refuses a call of a turn whose ending is already known.
pub const ENDED: &str = "The work already ended.";

/// What a turn's feed is: not tried yet, or tried and absent.
pub enum Slot {
	Without,
	Feed(Rc<Feed>),
}

impl Feed {
	fn at(&self) -> u64 {
		u64::try_from(self.began.elapsed().as_millis()).unwrap_or(u64::MAX)
	}

	/// Take one step of the agent, unless the feed stopped.
	pub fn step(&self, step: Step) {
		let at = self.at();
		let mut inner = self.inner.borrow_mut();
		if matches!(inner.state, Lifecycle::Feeding { .. }) {
			inner.record.step(step, self.delta, at);
			drop(inner);
			self.news.notify_one();
		}
	}

	/// Say that `asked` was said to the agent while it worked.
	pub fn asked(&self, asked: &str, said: Option<LineRef>) {
		let at = self.at();
		let mut inner = self.inner.borrow_mut();
		if matches!(inner.state, Lifecycle::Feeding { .. }) {
			inner.record.asked(asked, said, at);
			drop(inner);
			self.news.notify_one();
		}
	}

	/// Say that a run failed for `reason` and the turn tries again.
	pub fn retrying(&self, reason: &str) {
		let at = self.at();
		let mut inner = self.inner.borrow_mut();
		if matches!(inner.state, Lifecycle::Feeding { .. }) {
			inner.record.retrying(reason, at);
		}
	}

	/// The turn ends with a failure line that says `line`. The record shows
	/// the first ending the turn's failure or decline gave it.
	pub fn failed(&self, line: &str) {
		let at = self.at();
		let Inner { record, state, .. } = &mut *self.inner.borrow_mut();
		if let Lifecycle::Feeding { end } = state {
			if end.is_none() {
				record.notice(line, at);
			}
			*end = Some(Ending::Failed);
			record.past_stopping();
		}
	}

	/// The turn's answer is fixed, so nothing stops it any more.
	pub fn answered(&self) {
		let Inner { record, state, .. } = &mut *self.inner.borrow_mut();
		if matches!(state, Lifecycle::Feeding { .. }) {
			record.past_stopping();
		}
	}

	/// A reader called the turn off by its stop control. `commands` first
	/// commits the stop: Ok once it is committed, after which the feed reads
	/// stopped whatever is still owed, and a refusal when nothing was
	/// committed, which changes nothing. While the turn works, the run in
	/// flight ends too and no other starts. Either way the record closes as
	/// stopped, once an idle turn's last command ends. A turn called off
	/// already is called off still, and an idle one asks again for whatever
	/// is left. A turn whose ending is known refuses the call with its line,
	/// and nothing changes.
	pub fn call_off(&self, commands: impl FnOnce(TurnId) -> Result<(), &'static str>) -> Result<(), &'static str> {
		let Inner { record, state, .. } = &mut *self.inner.borrow_mut();
		match state {
			Lifecycle::Feeding { end } if record.stops(STOP) => {
				commands(self.id)?;
				*end = Some(Ending::Stopped);
				record.past_stopping();
				self.called_off.send_replace(true);
				self.log.line(&format!("turn {}: a reader stopped it", self.id.0));
				self.news.notify_one();
				Ok(())
			}
			Lifecycle::Feeding { .. } if *self.called_off.borrow() => Ok(()),
			Lifecycle::Idle { end } if record.stops(STOP) => {
				commands(self.id)?;
				if end.replace(Ending::Stopped).is_none() {
					self.log.line(&format!(
						"turn {}: a reader stopped the commands it left running",
						self.id.0
					));
				}
				Ok(())
			}
			_ => Err(ENDED),
		}
	}

	/// Holds true once a reader called the turn off.
	pub fn called_off(&self) -> watch::Receiver<bool> {
		self.called_off.subscribe()
	}

	/// Which requests a reader can answer, and the answers they give.
	pub fn answers(&self) -> (Answering, mpsc::Receiver<RequestedAnswer>) {
		let (send, receive) = mpsc::channel(REPLIES);
		self.replied.replace(Some(send));
		(self.answering.get(), receive)
	}

	/// The operator's reference lists the turn, so the operator answers any
	/// request through it.
	pub fn listed(&self) {
		self.answering.set(Answering {
			questions: true,
			approvals: true,
		});
	}

	/// Answer the waiting request whose control is numbered `control` with
	/// `reply`. The run that waits on it settles it.
	/// The receipt reports the response's transport outcome.
	pub fn answer(&self, control: Held, reply: Reply) -> Result<oneshot::Receiver<AnswerDelivery>, &'static str> {
		let mut inner = self.inner.borrow_mut();
		if !matches!(inner.state, Lifecycle::Feeding { .. }) {
			return Err(SETTLED);
		}
		let (key, request) = inner.record.request(control).ok_or(SETTLED)?;
		let answer = match reply {
			Reply::Answer(answer) if request.takes(&answer) => Some(answer),
			Reply::Answer(_) => return Err(NOT_OFFERED),
			Reply::Decline => None,
		};
		let key = key.to_owned();
		// A run that already ended has stopped waiting, and its record
		// declines what it left waiting.
		let (accepted, receipt) = oneshot::channel();
		self.replied
			.borrow()
			.as_ref()
			.ok_or(SETTLED)?
			.try_send(RequestedAnswer {
				reply: (key, answer),
				accepted,
			})
			.map_err(|error| match error {
				mpsc::error::TrySendError::Full(_) => REPLY_QUEUE_FULL,
				mpsc::error::TrySendError::Closed(_) => SETTLED,
			})?;
		inner.record.answered(control);
		Ok(receipt)
	}

	/// The control of the request the step numbered `entry` asks while it
	/// waits, and whose answer it waits for.
	pub fn waiting_on(&self, entry: EntryId) -> Option<(Held, Asking)> {
		self.inner.borrow().record.waiting_on(entry)
	}

	/// The link every reader of the turn's agent line follows to the record.
	pub fn link(&self) -> &LineLink {
		&self.link
	}

	pub fn acts_in(&self, conversation: &ConversationId) -> bool {
		self.direct.borrow().acts_in(&self.conversation, conversation)
	}

	/// The feed retains who may act while the turn owns background work.
	pub fn asked_by(&self, asker: crate::bot::classify::Asker<'_>) -> bool {
		self.direct
			.borrow()
			.asked_by(asker)
			.unwrap_or_else(|| self.askers.iter().any(|held| held.borrowed().matches(self.kind, asker)))
	}

	pub fn room_asker(&self) -> Option<rooms_application::room::author::Author> {
		if self.kind != crate::bot::rooms::Kind::Room {
			return None;
		}
		let author = self.askers.first()?.author?;
		self.askers
			.iter()
			.all(|asker| asker.author == Some(author))
			.then_some(author)
	}

	/// Whether this is the feed of the transcript hosted as `handle`.
	pub fn feeds(&self, handle: Handle) -> bool {
		self.handle == handle
	}

	/// The transcript a command's terminal opens under, and the number it
	/// opens at, while the feed feeds.
	pub fn under(&self) -> Option<(Handle, Held)> {
		let mut inner = self.inner.borrow_mut();
		if !matches!(inner.state, Lifecycle::Feeding { .. }) {
			return None;
		}
		Some((self.handle, inner.record.reserve()?))
	}

	/// The transcript this feed writes.
	pub fn handle(&self) -> Handle {
		self.handle
	}

	/// Link the thread the turn runs on, shown as `thread`, from the
	/// transcript's head. A link the session refuses leaves the head without
	/// it, and the turn goes on.
	pub async fn thread<R: Rooms>(&self, rooms: &R, thread: Handle) {
		if !self.direct.borrow().original() {
			return;
		}
		let number = {
			let mut inner = self.inner.borrow_mut();
			if !matches!(inner.state, Lifecycle::Feeding { .. }) {
				return;
			}
			let Some(number) = inner.record.reserve() else {
				return;
			};
			number
		};
		// The link lands before the head names it, so a reader never follows
		// a number that leads nowhere yet.
		if let Err(error) = within(HOSTING_DEADLINE, rooms.link(self.handle, number, thread)).await {
			// tolerant: the turn's record is whole without its thread.
			self.log.line(&format!(
				"turn {}: the transcript does not link the agent's session: {}",
				self.id.0, error.message
			));
			return;
		}
		let mut inner = self.inner.borrow_mut();
		if self.direct.borrow().original()
			&& matches!(inner.state, Lifecycle::Feeding { .. })
			&& inner.record.thread(number)
		{
			drop(inner);
			self.news.notify_one();
		}
	}

	/// Link the command named `name`, whose terminal opened at `number` under the
	/// transcript, in an entry of the record. Whether the record took it: a
	/// feed that stopped or closed takes nothing.
	pub fn command(&self, name: &str, number: Held) -> bool {
		let at = self.at();
		let mut inner = self.inner.borrow_mut();
		if !matches!(inner.state, Lifecycle::Feeding { .. }) || !inner.record.command(name, number, at) {
			return false;
		}
		drop(inner);
		self.news.notify_one();
		true
	}

	/// The turn ends with no reply, because the agent chose none. Told once.
	pub fn declined(&self) {
		let at = self.at();
		let Inner { record, state, .. } = &mut *self.inner.borrow_mut();
		if let Lifecycle::Feeding { end } = state
			&& end.is_none()
		{
			record.declined(at);
			*end = Some(Ending::Done);
			record.past_stopping();
		}
	}

	/// The turn ends without a reply for a reason that is not the agent's.
	pub fn stopped(&self) {
		let Inner { record, state, .. } = &mut *self.inner.borrow_mut();
		if let Lifecycle::Feeding { end } = state {
			*end = Some(Ending::Stopped);
			record.past_stopping();
		}
	}

	/// The next change to send. The record is read only while the feed feeds
	/// and only when nothing is queued, so a stopped or closed feed sends what
	/// its close queued and nothing else.
	fn next(&self) -> Option<Out> {
		let mut inner = self.inner.borrow_mut();
		if inner.queue.is_empty() && matches!(inner.state, Lifecycle::Feeding { .. }) {
			let taken = inner.record.take();
			inner.queue.extend(taken);
		}
		inner.queue.pop_front()
	}

	/// Send `out`, bounded by the hosting deadline, or say why it was not
	/// sent. The one call everything the record hands on goes out by.
	async fn send<R: Rooms>(&self, rooms: &R, out: &Out) -> Result<(), String> {
		let failed = |error: RoomsError| error.message;
		match out {
			Out::Own(change @ TranscriptChange::Within(_)) => self.send_thread(rooms, change).await.map_err(failed),
			Out::Own(change) => within(HOSTING_DEADLINE, rooms.change::<Transcript>(self.handle, change))
				.await
				.map_err(failed),
			Out::Open { number, state } => {
				let handle = within(HOSTING_DEADLINE, rooms.open(&**state, Some((self.handle, *number))))
					.await
					.map_err(failed)?;
				self.inner.borrow_mut().opened.push((*number, handle));
				Ok(())
			}
			Out::Under { number, change } => {
				let opened = self
					.inner
					.borrow()
					.opened
					.iter()
					.find(|(held, _)| held == number)
					.copied();
				// A subagent's changes follow its open, and a feed whose open
				// failed has stopped and sends nothing more of it.
				let Some((_, handle)) = opened else {
					return Err(format!("no subagent's transcript is open at {}", number.0));
				};
				within(HOSTING_DEADLINE, rooms.change::<Transcript>(handle, change))
					.await
					.map_err(failed)?;
				if matches!(change, TranscriptChange::Progress(Progress::Closed(_))) {
					self.inner.borrow_mut().opened.retain(|(held, _)| held != number);
				}
				Ok(())
			}
		}
	}

	/// Stop a feed whose call failed, logging the cause the first time. A feed
	/// that already stopped or closed stays as it is.
	fn stop(&self, cause: &str) {
		let mut inner = self.inner.borrow_mut();
		if matches!(inner.state, Lifecycle::Feeding { .. } | Lifecycle::Idle { .. }) {
			self.log.line(&format!(
				"turn {}: the transcript stops following the turn: {cause}",
				self.id.0
			));
			inner.state = Lifecycle::Stopped {
				cause: cause.to_owned(),
			};
			inner.queue.clear();
		}
	}

	/// Run `run`, sending what the agent does as it does it. The pump ends
	/// once nothing is pending after the run ends, or after the call in flight
	/// once the feed stops, and it never delays the run.
	pub async fn pump<R: Rooms, T>(&self, rooms: &R, run: impl Future<Output = T>) -> T {
		self.over.set(false);
		let running = async {
			let out = run.await;
			self.over.set(true);
			self.news.notify_one();
			out
		};
		let (out, ()) = tokio::join!(running, self.drain(rooms));
		out
	}

	async fn drain<R: Rooms>(&self, rooms: &R) {
		// What is left when the run ends goes with the close, after the answer.
		while !self.over.get() && self.feeding() {
			self.retire_direct_offer(rooms);
			if self.over.get() {
				return;
			}
			if self.send_direct_offer(rooms).await {
				continue;
			}
			match self.next() {
				Some(change) => {
					if !self.send_or_stop(rooms, &change).await {
						return;
					}
				}
				None => self.news.notified().await,
			}
		}
	}

	/// Send `out` by the one rule for a turn's steps: a call that fails stops
	/// the feed. Whether it went.
	async fn send_or_stop<R: Rooms>(&self, rooms: &R, out: &Out) -> bool {
		let sent = self.send(rooms, out).await;
		if let Err(error) = &sent {
			self.stop(error);
		}
		sent.is_ok()
	}

	/// Send what is queued, and what the record holds while the feed feeds,
	/// until the first call that fails stops the feed. Whether all of it went.
	async fn flush<R: Rooms>(&self, rooms: &R) -> bool {
		while let Some(change) = self.next() {
			if !self.send_or_stop(rooms, &change).await {
				return false;
			}
		}
		true
	}

	fn feeding(&self) -> bool {
		matches!(self.inner.borrow().state, Lifecycle::Feeding { .. })
	}

	/// Close the record by the one rule for every call: what the turn left
	/// pending goes first, with the end of the answer the record held back,
	/// then the record closes with the turn's ending and its closes go, the
	/// last one included. A feed that stopped, before or here, sends only the
	/// close as lost, to each subagent's transcript still open and then to the
	/// turn's, and a lost close that fails is logged and not tried again. So
	/// a stopped or failed turn also ends lost when one of its last calls
	/// fails, a subagent's close that fails ends the turn lost, and a turn's
	/// own close that fails is followed by one lost close. A closed feed
	/// sends nothing more. Nothing here delays the turn beyond the calls'
	/// bound.
	async fn close<R: Rooms>(&self, rooms: &R) {
		self.retire_direct_offer(rooms);
		if self.feeding() {
			let at = self.at();
			self.inner.borrow_mut().record.release_held(at);
		}
		self.flush(rooms).await;
		if self.close_record() {
			self.flush(rooms).await;
		}
		let unplaced = self.inner.borrow().record.unplaced().clone();
		if unplaced.any() {
			self.log.line(&format!(
				"turn {}: the transcript left steps out: {unplaced:?}",
				self.id.0
			));
		}
		let (cause, opened) = {
			let Inner { state, opened, .. } = &mut *self.inner.borrow_mut();
			match std::mem::replace(state, Lifecycle::Closed) {
				Lifecycle::Stopped { cause } => (cause, std::mem::take(opened)),
				Lifecycle::Feeding { .. } | Lifecycle::Idle { .. } | Lifecycle::Closed => return,
			}
		};
		for (_, handle) in opened {
			self.close_lost(rooms, handle, "a subagent's transcript", &cause).await;
		}
		self.close_lost(rooms, self.handle, "the transcript", &cause).await;
	}

	/// Close the record with the turn's ending and queue what that says,
	/// while the feed feeds or idles. Whether it did.
	fn close_record(&self) -> bool {
		let at = self.at();
		let Inner {
			record, state, queue, ..
		} = &mut *self.inner.borrow_mut();
		let (Lifecycle::Feeding { end } | Lifecycle::Idle { end }) = state else {
			return false;
		};
		record.close(end.unwrap_or(Ending::Done), at);
		queue.extend(record.take());
		true
	}

	/// Close the transcript hosted as `handle`, named `which`, as lost after
	/// the feed stopped for `cause`.
	async fn close_lost<R: Rooms>(&self, rooms: &R, handle: Handle, which: &str, cause: &str) {
		let lost = TranscriptChange::Progress(Progress::Closed(Ending::Lost));
		if let Err(error) = within(HOSTING_DEADLINE, rooms.change::<Transcript>(handle, &lost)).await {
			// tolerant: the transcript stays as the host last held it and
			// ends as lost with the connection. The turn's answer stands.
			self.log.line(&format!(
				"turn {}: {which} could not be closed as lost after it stopped following ({cause}): {}",
				self.id.0, error.message
			));
		}
	}
}

impl<R: Rooms> Env<'_, R> {
	/// The feed of turn `id`, when it has one.
	pub fn feed(&self, id: TurnId) -> Option<Rc<Feed>> {
		match self.feeds.borrow().get(&id) {
			Some(Slot::Feed(feed)) => Some(feed.clone()),
			_ => None,
		}
	}
}

mod direct;
mod ending;
mod opening;
#[cfg(test)]
mod tests;
