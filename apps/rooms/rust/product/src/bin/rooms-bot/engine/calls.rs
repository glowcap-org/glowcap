//! Answering the calls readers make of the controls of a turn, a background
//! command, or the thread a turn runs on: Stop, the answer to a request the
//! agent made, and a change to one of the thread's settings.
//! The session sends the bot each call, the turn or the command whose object
//! it names takes it or refuses it, and the bot answers once.
//!
//! A call changes only its turn's feed or signals its command, so answering
//! runs beside the serving loop and neither waits for the other. Each call has
//! the same hosting bound. Replies and settings can wait for the agent while
//! the loop takes subsequent calls.
use super::{
	Env, acts,
	deliver::within,
	feed::{ENDED, HOSTING_DEADLINE, SETTLED, Slot},
	shown_threads::Asked,
};
use crate::bot::{
	background,
	error::Error,
	fault::{self, Fail},
	record::STOP,
	reminders::now,
	rooms::{Called, Rooms},
	runner::AnswerDelivery,
};
use futures_util::{StreamExt, stream::FuturesUnordered};
use rooms_application::live::transcript;
use rooms_platform::storage::StorageError;
use std::convert::Infallible;
use tokio::sync::oneshot;

/// Refuses a call that is not one the object's control takes.
const NO_SUCH_CALL: &str = "This work takes no such call.";
/// Refuses a stop whose commands could not be asked to stop, so nothing
/// was stopped.
const NOT_STOPPED: &str = "The work could not be stopped. Try again.";

/// What a call does at once, or the change it asks of a thread.
enum Taken {
	Now(Result<(), &'static str>),
	Later(Pending),
}

enum Pending {
	Setting(Box<Asked>),
	Answer(oneshot::Receiver<AnswerDelivery>),
}

impl Pending {
	async fn settle<R: Rooms>(self, env: &Env<'_, R>) -> Result<(), &'static str> {
		match self {
			Self::Setting(change) => change.settle(env).await,
			Self::Answer(receipt) => match receipt.await {
				Ok(AnswerDelivery::Sent) => Ok(()),
				Ok(AnswerDelivery::Settled) => Err(SETTLED),
				Ok(AnswerDelivery::Unconfirmed) | Err(_) => Err("The bot couldn’t confirm sending the response."),
			},
		}
	}
}

/// What `called` does to the turn, the command, or the thread it names.
fn take<R: Rooms>(env: &Env<'_, R>, called: &Called) -> Taken {
	if let Some(taken) = env.background.take(called, NO_SUCH_CALL) {
		return Taken::Now(taken);
	}
	if let Some(asked) = env.shown_threads.take(called, NO_SUCH_CALL) {
		return asked.map_or_else(
			|refused| Taken::Now(Err(refused)),
			|change| Taken::Later(Pending::Setting(Box::new(change))),
		);
	}
	match take_turn(env, called) {
		Ok(Some(receipt)) => Taken::Later(Pending::Answer(receipt)),
		Ok(None) => Taken::Now(Ok(())),
		Err(reason) => Taken::Now(Err(reason)),
	}
}

/// What `called` does to the turn it names: nothing either refuses.
fn take_turn<R: Rooms>(
	env: &Env<'_, R>,
	called: &Called,
) -> Result<Option<oneshot::Receiver<AnswerDelivery>>, &'static str> {
	let feeds = env.feeds.borrow();
	let feed = feeds.values().find_map(|slot| match slot {
		Slot::Feed(feed) if feed.feeds(called.handle) => Some(feed),
		_ => None,
	});
	// A turn or a command that ended has closed its object, so a call that
	// names it crossed that close.
	let feed = feed.ok_or(ENDED)?;
	let call = &called.call;
	if call.control != STOP {
		let reply = transcript::Reply::called(call.verb.as_str(), &call.body).ok_or(NO_SUCH_CALL)?;
		return feed.answer(call.control, reply).map(Some);
	}
	if call.verb.as_str() != transcript::STOP || !call.body.is_empty() {
		return Err(NO_SUCH_CALL);
	}
	// The ledger write commits a running turn's stop, and everything after
	// follows it: the stop is saved before any command is asked to stop,
	// because that ask cannot be taken back. Once saved, the turn is stopped
	// whatever the ask answers, and a failed ask is owed by the think that
	// acts on the saved stop. An idle turn already ended, so the ledger
	// saves nothing and only its commands stop: a failed ask there commits
	// nothing, is refused, and the reader's next stop asks again.
	feed.call_off(|turn| {
		let saved = if fault::fails(Fail::StopWrite) {
			Err(Error::Storage(StorageError::Io(std::io::Error::from_raw_os_error(5))))
		} else {
			env.ledger.borrow_mut().call_off(env.store, turn)
		};
		let saved = saved.map_err(|error| {
			env.store
				.log(&format!("turn {}: the stop could not be saved: {error}", turn.0));
			NOT_STOPPED
		})?;
		match background::stop_turn(env.store.root(), turn, now()) {
			Ok(()) => Ok(()),
			Err(error) => {
				let owed = if saved {
					", which the stopped turn asks again"
				} else {
					""
				};
				env.store.log(&format!(
					"turn {}: its commands could not be asked to stop{owed}: {error}",
					turn.0
				));
				if saved { Ok(()) } else { Err(NOT_STOPPED) }
			}
		}
	})
	.map(|()| None)
}

/// Answer each call a reader makes, and take each act a member says, until
/// dropped. An act is a call of the same objects, so it is taken as one is,
/// and nobody is told its outcome but the log.
pub async fn answer<R: Rooms>(env: &Env<'_, R>) -> Infallible {
	let mut asked = FuturesUnordered::new();
	loop {
		let (called, outcome, by_act) = tokio::select! {
			called = env.rooms.called() => (called, None, None),
			heard = env.acts.next() => match acts::call(env, &heard) {
				Ok(called) => (called, None, Some(heard.conversation)),
				Err(why) => {
					acts::ignored(env, &heard, why);
					continue;
				}
			},
			Some(settled) = asked.next(), if !asked.is_empty() => settled,
		};
		let (called, outcome, by_act) = match (outcome, by_act) {
			(Some(outcome), by_act) => (called, outcome, by_act),
			(None, by_act) => match take(env, &called) {
				Taken::Now(outcome) => (called, outcome, by_act),
				Taken::Later(pending) => {
					asked.push(async move {
						let outcome = pending.settle(env).await;
						(called, Some(outcome), by_act)
					});
					continue;
				}
			},
		};
		match by_act {
			Some(conversation) => acts::log(env, &conversation, outcome),
			None => settle(env, &called, outcome).await,
		}
	}
}

/// Tell the session what a reader's call came to.
async fn settle<R: Rooms>(env: &Env<'_, R>, called: &Called, outcome: Result<(), &'static str>) {
	if let Err(error) = within(HOSTING_DEADLINE, env.rooms.settle(called, outcome)).await {
		// tolerant: the session refuses a call nobody settled once
		// MAX_CALL_MS passes, and what the call did to the turn stands.
		env.store
			.log(&format!("a reader's call went unanswered: {}", error.message));
	}
}
