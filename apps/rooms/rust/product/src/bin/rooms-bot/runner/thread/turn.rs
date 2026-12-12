//! One turn on a live thread: what it hears, how it stops, and whether the
//! thread is handed back.
use super::waiting::Requests;
use super::*;
use crate::bot::engine::DirectRun;
use crate::bot::runner::{AskerPresence, AskerWatch};

/// How a turn on a thread stopped.
enum Stop {
	SessionNotSaved(String),
	Settled { ready: bool },
	Ended(Ended),
	Shutdown,
	CalledOff,
	Deadline,
}

/// What one turn on a thread hears from outside and where its steps go, as
/// [`super::super::run`] takes them.
pub struct Hearing<'a> {
	pub harness: &'a dyn Harness,
	pub told: Told<'a>,
	pub deadline: Duration,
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
		let mut fold = Fold::new(hearing.harness.text_is_delta());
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
	harness: &dyn Harness,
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
		return Err(Untaken::Ended(
			ended.map_or_else(Vec::new, |ended| exited(harness, ended)),
		));
	}
	Ok(Taken(live))
}

/// What the bot logs of a waiting process that ended before it took a turn:
/// its exit as the harness classifies it, then what the holding task noted.
fn exited(harness: &dyn Harness, ended: Ended) -> Vec<String> {
	let how = match harness.exit(ended.code, &ended.tail) {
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
		harness,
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
		wait,
		asker: observe,
		mut direct,
		mut session_opened,
	} = told;
	let ends = Instant::now() + deadline;
	let mut listening = true;
	let mut replying = true;
	// The requests a reader can answer, each with when its wait ends.
	let mut waiting = Requests::default();
	let mut asker: Option<AskerWatch> = None;
	// The lines this turn passed on, and how many of them the thread took by
	// the last time it settled.
	let mut sent: u64 = 0;
	let mut taken: u64 = 0;
	let stop = 'running: loop {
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
			() = sleep_until(ends) => break Stop::Deadline,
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
			reply = replied.recv(), if replying => match reply {
				Some(request) => {
					if waiting.answer(&request.reply.0, Instant::now()) {
						live.send(Command::Answer(request.reply, Some(request.accepted)));
					} else {
						let _ = request.accepted.send(AnswerDelivery::Settled);
					}
				}
				None => replying = false,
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
					for signal in signals {
						if let Err(error) = fold.observe(&signal, &mut session_opened) {
							break 'running Stop::SessionNotSaved(error.to_string());
						}
						if let Signal::Step(step) = signal {
							let mut waiting_for_asker = false;
							let mut direct_question = None;
							match &step.act {
								Act::Ask { key, ask } if answering.waits(ask.asking) => {
									let now = Instant::now();
									if ask.asking == Asking::Question && asker.is_none() {
										asker = observe.as_ref().and_then(|open| open());
										if let Some(watch) = &mut asker {
											waiting.presence(*watch.changes.borrow_and_update(), now);
										}
									}
									waiting_for_asker = waiting.open(key.clone(), ask.asking, now, wait);
									if direct.is_some() && ask.asking == Asking::Question {
										direct_question = Some((key.clone(), now, (now + wait).min(ends)));
									}
								}
								Act::Ask { key, .. } => live.send(Command::Answer((key.clone(), None), None)),
								Act::Settled { key, .. } => waiting.settle(key),
								_ => {}
							}
							sink(step);
							if let (Some(run), Some((key, now, hard))) = (&direct, direct_question) {
								run.opened(&key, now, hard);
							}
							if waiting_for_asker {
								sink(Step::of(Act::QuestionStatus(QuestionStatus::WaitingForAsker)));
							}
						}
					}
					if let Some((receipt, delivery)) = receipt {
						let _ = receipt.send(delivery);
					}
				}
				Some(Event::Settled { ready, said: took }) => {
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
	if (unsent || taken < sent) && matches!(stop, Stop::Settled { .. } | Stop::Deadline) {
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
	let heard = if fold.engaged { Heard::Engaged } else { Heard::Silent };
	let session = fold.session.clone();
	let notes = fold.notes.clone();
	let asked = asked.as_deref();
	let (finish, kept) = match stop {
		Stop::SessionNotSaved(detail) => {
			live.end().await;
			(Finish::SessionNotSaved(detail), None)
		}
		// A halt ends the turn's thinking, so the agent stops its work too
		// and takes the turn again from the start once the access returns.
		Stop::Shutdown => (Finish::Cancelled, cancelled(live, false).await),
		Stop::CalledOff => (Finish::CalledOff, cancelled(live, false).await),
		Stop::Deadline => {
			// A prompt still queued behind unrelated foreground can expire
			// without ending that provider's work.
			let kept = cancelled(live, true).await;
			let finish = match fold.answer {
				Some(_) => decide(harness, fold, None, "", asked),
				None => Finish::TimedOut,
			};
			(finish, kept)
		}
		Stop::Settled { ready } => {
			// A settled turn said everything in its signals, so it reads as an
			// exit with nothing more to say.
			let finish = decide(harness, fold, Some(0), "", asked);
			if ready {
				(finish, Some(live))
			} else {
				live.close().await;
				(finish, None)
			}
		}
		Stop::Ended(ended) => {
			live.close().await;
			(decide(harness, fold, ended.code, &ended.tail, asked), None)
		}
	};
	let ran = Ran {
		finish,
		heard,
		session,
		notes,
	};
	(ran, kept)
}

/// Cancel the work of a turn called off or halted, and hand the thread back
/// when the harness stopped within [`CANCEL_GRACE`] and can take the next
/// turn. Otherwise the process ends.
async fn cancelled(mut live: Live, only_waiting: bool) -> Option<Live> {
	live.send(Command::Cancel { only_waiting });
	let stopped = timeout(CANCEL_GRACE, async {
		loop {
			match live.events.recv().await {
				Some(Event::Begun { .. } | Event::Signals(_, _) | Event::SessionOpened(_, _)) => {}
				Some(Event::Settled { ready, .. }) => return ready,
				Some(Event::Uncancellable | Event::Ended(_)) | None => return false,
			}
		}
	})
	.await
	.unwrap_or(false);
	if stopped {
		return Some(live);
	}
	live.end().await;
	None
}
