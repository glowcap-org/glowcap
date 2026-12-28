//! One turn on a live thread: what it hears, how it stops, and whether the
//! thread is handed back.
use super::waiting::Requests;
use super::*;
use crate::bot::engine::DirectRun;
use crate::bot::runner::{AskerPresence, AskerWatch, Deadline, OperatorListing};

/// How a turn on a thread stopped.
enum Stop {
	SessionNotSaved(String),
	RequestsUnavailable,
	Settled { ready: bool },
	Ended(Ended),
	Shutdown,
	CalledOff,
	Deadline,
}

/// What one turn on a thread hears from outside and where its steps go, as
/// [`super::super::run`] takes them.
pub struct Hearing<'a> {
	pub told: Told<'a>,
	/// The reply's deadline, which the agent's work moves.
	pub deadline: Deadline,
	pub shutdown: &'a mut watch::Receiver<bool>,
	pub sink: &'a mut dyn FnMut(Step),
}

/// A thread that ran its last turn and took the conversation's next: its
/// process has the prompt, and nothing it says is heard yet.
pub struct Taken(Live);

impl Taken {
	/// Hear the turn to its end, as [`Opened::first`] hears a new thread's.
	pub async fn hear(self, hearing: Hearing<'_>) -> (Ran, Option<Live>) {
		// The thread's session already holds the conversation, so a failure of
		// this turn never proves it unusable.
		let mut fold = Fold::new();
		fold.engaged = true;
		turn(self.0, fold, None, hearing).await
	}
}

/// Why a waiting thread did not take the turn.
pub enum Untaken {
	/// The stop signal was up, so the turn never began and the thread waits on.
	Stopped(Box<(Ran, Live)>),
	/// Its process has ended, so the turn starts a new one. Holds what the bot
	/// logs of that end.
	Ended(Vec<String>),
}

/// Give the thread's process the prompt of the conversation's next turn,
/// with nothing heard yet.
pub async fn take(
	mut live: Live,
	prompt: String,
	shutdown: &watch::Receiver<bool>,
	separate_audience: bool,
) -> Result<Taken, Untaken> {
	if *shutdown.borrow() {
		let ran = Ran {
			finish: Finish::Cancelled,
			heard: Heard::NeverRan,
			session: None,
			notes: Vec::new(),
		};
		return Err(Untaken::Stopped(Box::new((ran, live))));
	}
	live.send(Command::Begin {
		prompt,
		separate_audience,
	});
	// Everything told before the thread took this turn belongs to an earlier
	// one, such as the first turn of a thread a reopen parked. A process that
	// ended meanwhile is logged as a turn's exit is.
	let mut ended = None;
	let taken = loop {
		match live.events.recv().await {
			Some(Event::Begun { taken }) => break taken,
			Some(Event::Ended(exit)) => ended = Some(exit),
			Some(_) => {}
			None => break false,
		}
	};
	if !taken {
		live.close().await;
		return Err(Untaken::Ended(ended.map_or_else(Vec::new, exited)));
	}
	Ok(Taken(live))
}

/// What the bot logs of a waiting process that ended before it took a turn:
/// its exit as the adapter reports it, then what the holding task noted.
fn exited(ended: Ended) -> Vec<String> {
	let how = match crate::bot::harness::adapter_exit(ended.code, &ended.tail) {
		Some((_, detail)) => format!("the waiting agent ended before it took the turn: {detail}"),
		None => "the waiting agent ended before it took the turn".to_owned(),
	};
	std::iter::once(how).chain(ended.notes).collect()
}

/// Hear one turn on a live thread to its end, and hand the thread back when
/// it can take the next. `asked` is the session the turn's process was asked
/// to resume.
pub(super) async fn turn(
	mut live: Live,
	mut fold: Fold,
	asked: Option<String>,
	hearing: Hearing<'_>,
) -> (Ran, Option<Live>) {
	let Hearing {
		told,
		deadline,
		shutdown,
		sink,
	} = hearing;
	let Told {
		mut said,
		mut called_off,
		mut replied,
		answering,
		accepts_answer_to,
		mut operator_listing,
		allow_pending_operator,
		wait,
		asker: observe,
		mut direct,
		mut session_opened,
		..
	} = told;
	let mut listening = true;
	let mut answer_route_lost = false;
	let mut operator_can_answer = operator_listing
		.as_mut()
		.is_some_and(|listing| listing.borrow_and_update().can_wait(allow_pending_operator));
	// The requests a reader can answer, each with when its wait ends.
	let mut waiting = Requests::default();
	let mut asker: Option<AskerWatch> = None;
	// The lines this turn passed on, and how many of them the thread took by
	// the last time it settled.
	let mut sent: u64 = 0;
	let mut taken: u64 = 0;
	// Whether the agent holds the prompt behind work that is not this turn's.
	// The wait for its work starts again for as long as it does, as a wait
	// for the bot's own agent does, unless no reader can stop the turn.
	let mut queued = false;
	let stop = 'running: loop {
		let ends = deadline.ends();
		if let Some(run) = &direct {
			let now = Instant::now();
			run.retire_if(|key| now < ends && waiting.can_move(key, now));
		}
		if asker.is_some() && !waiting.question() {
			asker = None;
			waiting.presence(AskerPresence::Unknown, Instant::now());
		}
		let wait_ends = waiting.due();
		tokio::select! {
			biased;
			() = stopping(shutdown) => break Stop::Shutdown,
			() = stopping(&mut called_off) => break Stop::CalledOff,
			() = sleep_until(ends) => {
				if queued && !deadline.held() {
					deadline.heard();
					continue;
				}
				break Stop::Deadline;
			}
			() = sleep_until(wait_ends.unwrap_or(ends)), if wait_ends.is_some() => {
				if let Some(status) = waiting.expire(Instant::now(), &live, asker.as_ref()) {
					sink(Step::of(Act::QuestionStatus(status)));
				}
			}
			presence = async {
				match asker.as_mut() {
					Some(watch) => watch.changes.changed().await.map(|()| *watch.changes.borrow_and_update()).ok(),
					None => std::future::pending().await,
				}
			} => {
				if presence.is_none() {
					asker = None;
				}
				if let Some(status) = waiting.presence(presence.unwrap_or(AskerPresence::Unknown), Instant::now()) {
					sink(Step::of(Act::QuestionStatus(status)));
				}
			}
			listing = listing_change(operator_listing.as_mut()), if operator_listing.is_some() => {
				operator_can_answer = listing.is_some_and(|state| state.can_wait(allow_pending_operator));
				if listing.is_none() {
					operator_listing = None;
				}
				if !operator_can_answer {
					waiting.operator_unavailable(&live);
				}
			}
			confirmed = waiting.confirmation() => {
				if let Some(status) = waiting.confirmed(confirmed, Instant::now(), &live) {
					sink(Step::of(Act::QuestionStatus(status)));
				}
			}
			text = said.recv(), if listening => match text {
				Some(text) => {
					live.send(Command::Say(text));
					sent += 1;
				}
				None => listening = false,
			},
			reply = async {
				match &mut replied {
					Some(replied) => replied.recv().await,
					None => std::future::pending().await,
				}
			} => match reply {
				Some(request) => {
					if waiting.answer(&request.reply.0, Instant::now()) {
						live.send(Command::Answer(request.reply, Some(request.accepted)));
					} else {
						let _ = request.accepted.send(AnswerDelivery::Settled);
					}
				}
				None => {
					replied = None;
					answer_route_lost = true;
					if waiting.pending() {
						break Stop::RequestsUnavailable;
					}
				}
			},
			command = DirectRun::next(direct.as_mut()) => {
				let now = Instant::now();
				if direct.as_ref().is_some_and(|run| {
					run.settle(command, now, |key| now < ends && waiting.can_move(key, now))
				}) {
					break Stop::CalledOff;
				}
			}
			event = live.events.recv() => match event {
				Some(Event::SessionOpened(id, receipt)) => {
					if let Err(error) = fold.observe(&Signal::Session(id), &mut session_opened) {
						break 'running Stop::SessionNotSaved(error.to_string());
					}
					let _ = receipt.send(());
				}
				Some(Event::Signals(signals, receipt)) => {
					// A step or other work shows the agent at work, and the wait
					// for its next sign starts again. A failure it reports is
					// not work.
					if signals
						.iter()
						.any(|signal| matches!(signal, Signal::Step(_) | Signal::Working))
					{
						deadline.heard();
					}
					for signal in signals {
						if let Err(error) = fold.observe(&signal, &mut session_opened) {
							break 'running Stop::SessionNotSaved(error.to_string());
						}
						if let Signal::Step(step) = signal {
							if let Act::AgentAvailability { waiting } = step.act {
								queued = waiting;
							}
							let request = match &step.act {
								Act::Ask { key, ask } => {
									if answer_route_lost {
										break 'running Stop::RequestsUnavailable;
									}
									let operator_only = !answering.waits(ask.asking);
									if operator_only && !operator_can_answer {
										live.send(Command::Answer((key.clone(), None), None));
										sink(step);
										continue;
									}
									Some((key.clone(), ask.asking, operator_only, Instant::now()))
								}
								Act::Settled { key, .. } => {
									waiting.settle(key);
									None
								}
								_ => None,
							};
							sink(step);
							if let Some((key, asking, operator_only, now)) = request {
								if accepts_answer_to.is_some_and(|accepts| !accepts(&key)) {
									fold.note("the transcript could not place an answerable request");
									break 'running Stop::RequestsUnavailable;
								}
								if asking == Asking::Question && asker.is_none() {
									asker = observe.as_ref().and_then(|open| open());
									if let Some(watch) = &mut asker {
										waiting.presence(*watch.changes.borrow_and_update(), now);
									}
								}
								if let Some(run) = &direct
									&& asking == Asking::Question
								{
									run.opened(&key, now, (now + wait).min(deadline.ends()));
								}
								if waiting.open(key, asking, operator_only, now, wait) {
									sink(Step::of(Act::QuestionStatus(QuestionStatus::WaitingForAsker)));
								}
							}
						}
					}
					if let Some((receipt, delivery)) = receipt {
						let _ = receipt.send(delivery);
					}
				}
				Some(Event::Settled { ready, taken: took }) => {
					taken = took;
					// The thread starts its next turn with what it was told late,
					// and that turn answers it.
					if ready && taken < sent {
						continue;
					}
					break Stop::Settled { ready };
				}
				Some(Event::Begun { .. } | Event::Uncancellable) => {}
				Some(Event::Ended(ended)) => break Stop::Ended(ended),
				None => break Stop::Ended(Ended {
					code: None,
					tail: String::new(),
					notes: vec!["the task holding the harness ended without a word".into()],
				}),
			},
		}
	};
	drop(direct);
	// From here nothing more is said, and a sender learns that from its refusal.
	// A line still queued, or said and not taken, was never answered.
	let unsent = said.try_recv().is_ok();
	drop(said);
	if (unsent || taken < sent) && matches!(stop, Stop::Settled { .. }) {
		fold.cut_short();
	}
	if let Stop::Ended(ended) = &stop {
		// The process ended with the turn unsettled, so what it said was
		// never answered whole.
		fold.cut_short();
		for note in &ended.notes {
			fold.note(note);
		}
	}
	let asked = asked.as_deref();
	let (finish, kept) = match stop {
		Stop::SessionNotSaved(detail) => {
			live.end().await;
			(Finish::SessionNotSaved(detail), None)
		}
		// A halt ends the turn's thinking, so the agent stops its work too
		// and takes the turn again from the start once the access returns.
		Stop::Shutdown => (Finish::Cancelled, halted(live).await),
		Stop::CalledOff => (Finish::CalledOff, halted(live).await),
		Stop::RequestsUnavailable => (Finish::RequestsUnavailable, halted(live).await),
		Stop::Deadline => {
			// A prompt no reader can stop, still queued behind unrelated
			// foreground, expires without ending that provider's work. What
			// the thread's holder
			// read of the agent before it took the cancel still counts: an
			// answer that crossed it is the turn's answer, as one a moment
			// earlier is.
			let (kept, took) = cancelled(live, true, |signals| {
				for signal in signals {
					if let Err(error) = fold.observe(&signal, &mut session_opened) {
						fold.note(&error.to_string());
					} else if let Signal::Step(step) = signal
						&& !matches!(step.act, Act::Ask { .. })
					{
						sink(step);
					}
				}
			})
			.await;
			// A line still queued, or said and not taken by the thread's
			// last word, was never answered, whatever the agent answered.
			if unsent || took.unwrap_or(taken) < sent {
				fold.cut_short();
			}
			let finish = match fold.answer {
				Some(_) => decide(&mut fold, None, "", asked),
				None => Finish::TimedOut,
			};
			(finish, kept)
		}
		Stop::Settled { ready } => {
			// A settled turn said everything in its signals, so it reads as an
			// exit with nothing more to say.
			let finish = decide(&mut fold, Some(0), "", asked);
			if ready {
				(finish, Some(live))
			} else {
				live.close().await;
				(finish, None)
			}
		}
		Stop::Ended(ended) => {
			live.close().await;
			(decide(&mut fold, ended.code, &ended.tail, asked), None)
		}
	};
	let (heard, session, notes) = fold.heard();
	let ran = Ran {
		finish,
		heard,
		session,
		notes,
	};
	(ran, kept)
}

/// Keep listening after publication so losing the operator's only route
/// can settle requests that nobody else can answer.
async fn listing_change(listing: Option<&mut watch::Receiver<OperatorListing>>) -> Option<OperatorListing> {
	let Some(listing) = listing else {
		return std::future::pending().await;
	};
	listing.changed().await.ok()?;
	Some(*listing.borrow_and_update())
}

/// Cancel the work of a turn called off or halted, and hand the thread back
/// when it can take the next turn.
async fn halted(live: Live) -> Option<Live> {
	cancelled(live, false, |_| {}).await.0
}

/// Cancel a turn's work, and hand the thread back when the harness stopped
/// within [`CANCEL_GRACE`] and can take the next turn. Otherwise the process
/// ends. `late` takes what the agent signals before it stops. Beside the
/// thread, how many lines said to it the thread had taken when it settled,
/// or none when it did not settle.
async fn cancelled(
	mut live: Live,
	only_waiting: bool,
	mut late: impl FnMut(Vec<Signal>),
) -> (Option<Live>, Option<u64>) {
	live.send(Command::Cancel { only_waiting });
	let settled = timeout(CANCEL_GRACE, async {
		loop {
			match live.events.recv().await {
				Some(Event::Signals(signals, _)) => late(signals),
				Some(Event::Begun { .. } | Event::SessionOpened(_, _)) => {}
				Some(Event::Settled { ready, taken }) => return Some((ready, taken)),
				Some(Event::Uncancellable | Event::Ended(_)) | None => return None,
			}
		}
	})
	.await
	.unwrap_or(None);
	let took = settled.map(|(_, taken)| taken);
	if settled.is_some_and(|(ready, _)| ready) {
		return (Some(live), took);
	}
	live.end().await;
	(None, took)
}
