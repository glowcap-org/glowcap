//! How a turn's feed ends: closed with the turn's ending, or held open as
//! idle while a command the turn left running still runs, and closed when
//! the last of them ends.
use super::{Feed, Inner, Lifecycle, Slot};
use crate::bot::{
	engine::{
		Env, Step as Next,
		deliver::{Settling, settle_agent_line},
	},
	error::Error,
	ledger::TurnId,
	rooms::Rooms,
};
use rooms_application::live::transcript::Ending;
use std::rc::Rc;

impl Feed {
	/// Hold the turn open as idle, because a command it left running still
	/// runs, and send what is pending by the pump's rule. Whether it did: a
	/// turn that failed or was stopped closes with that ending instead, and
	/// one whose feed stopped, before or here, closes as lost.
	async fn idle<R: Rooms>(&self, rooms: &R) -> bool {
		{
			let at = self.at();
			let Inner {
				record, state, queue, ..
			} = &mut *self.inner.borrow_mut();
			if !matches!(
				state,
				Lifecycle::Feeding {
					end: None | Some(Ending::Done)
				}
			) {
				return false;
			}
			record.idle(at);
			queue.extend(record.take());
			*state = Lifecycle::Idle { end: None };
		}
		self.retire_direct_offer(rooms);
		self.flush(rooms).await
	}

	fn is_idle(&self) -> bool {
		matches!(self.inner.borrow().state, Lifecycle::Idle { .. })
	}
}

/// End a running turn that will not think, because its way back to the room
/// is gone: drive its agent line until it settles, however long that takes,
/// because the ledger refuses to close a turn whose agent line is unsettled,
/// then close the turn and its record. Every close of a running turn is this
/// one. A stop leaves the turn as it is. `why` is what the log says.
pub async fn end_running<R: Rooms>(
	env: &Env<'_, R>,
	id: TurnId,
	why: &str,
	stop: &mut tokio::sync::watch::Receiver<bool>,
) -> Result<Next, Error> {
	if settle_agent_line(env, id, stop, None).await? == Settling::Stopped {
		return Ok(Next::Stopped);
	}
	super::super::shown_threads::turn_link::settle_line(env, id)?;
	crate::bot::engine::deliver::finish(env, id)?;
	env.store.log(&format!("turn {} ended because {why}", id.0));
	if let Some(feed) = env.feed(id) {
		feed.stopped();
	}
	finish(env, id).await;
	Ok(Next::Finished)
}

/// Whether a turn whose stage ended with `step` is over for its feed: it
/// finished, or it failed and `in_ledger` says it is gone from the ledger, so
/// nothing runs it again. The turn's own future closes the feed, and this is
/// the one place that says when. A turn that will run again keeps its feed.
pub fn ends_with(step: &Result<Next, Error>, in_ledger: bool) -> bool {
	match step {
		Ok(step) => *step == Next::Finished,
		Err(_) => !in_ledger,
	}
}

/// End the feed of turn `id`: close its record with the ending it holds,
/// send what is pending, and drop it. A turn that ended done while a command
/// it asked for still runs is not finished: its record stays open as idle,
/// so no reader takes it as finished, until [`after_command`] closes it. A
/// turn with no feed ends as it did.
pub async fn finish<R: Rooms>(env: &Env<'_, R>, id: TurnId) {
	if env.background.runs_for(id)
		&& let Some(feed) = env.feed(id)
		&& (feed.is_idle() || feed.idle(env.rooms).await)
	{
		return;
	}
	if let Some(feed) = take(env, id) {
		close_owned(env, id, feed).await;
	}
}

/// Claim the feed before its terminal writes start. A command that ends
/// once it was claimed will find no idle feed to close.
pub(in crate::bot::engine) fn take<R: Rooms>(env: &Env<'_, R>, id: TurnId) -> Option<Rc<Feed>> {
	match env.feeds.borrow_mut().remove(&id) {
		Some(Slot::Feed(feed)) => Some(feed),
		Some(Slot::Without) | None => None,
	}
}

pub(in crate::bot::engine) async fn close_owned<R: Rooms>(env: &Env<'_, R>, id: TurnId, feed: Rc<Feed>) {
	feed.close(env.rooms).await;
	if env.config.shared_session() {
		env.operator.changed();
	} else {
		super::super::operator::done(env, id).await;
	}
}

/// A command turn `turn` asked for ended. When it was the turn's last and
/// the turn is idle, the turn finishes.
pub async fn after_command<R: Rooms>(env: &Env<'_, R>, turn: TurnId) {
	if !env.background.runs_for(turn) && env.feed(turn).is_some_and(|feed| feed.is_idle()) {
		finish(env, turn).await;
	}
}
