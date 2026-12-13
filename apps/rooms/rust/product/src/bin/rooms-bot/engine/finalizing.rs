//! Finish optional transcript writes after a shared turn delivered its reply.
//! A turn with a running command still uses the feed's idle transition.
use super::{Ended, Env, Error, Loop, Rooms, Stage, Step, TurnId, feed};
use std::{future::Future, pin::Pin, rc::Rc};

/// Only these closes may run after their conversation's lane was released.
pub(super) const MAX_CLOSING: usize = 2;

pub(super) type Closing<'a> = Pin<Box<dyn Future<Output = ()> + 'a>>;

pub(super) async fn after_stage<R: Rooms>(
	env: &Env<'_, R>,
	id: TurnId,
	stage: Stage,
	step: &Result<Step, Error>,
) -> Option<Rc<feed::Feed>> {
	if !feed::ends_with(step, env.ledger.borrow().phase(id).is_some()) {
		return None;
	}
	if env.config.shared_session()
		&& stage == Stage::Deliver
		&& matches!(step, Ok(Step::Finished))
		&& !env.background.runs_for(id)
	{
		return feed::take(env, id);
	}
	feed::finish(env, id).await;
	None
}

impl<R: Rooms> Loop<'_, R> {
	pub(super) fn finalize(&mut self, mut ended: Ended) -> Option<Ended> {
		let Some(feed) = ended.closing.take() else {
			return Some(ended);
		};
		let closed = feed::close_owned(self.env, ended.id, feed);
		if self.finalizing.len() < MAX_CLOSING {
			self.finalizing.push(Box::pin(closed));
			Some(ended)
		} else {
			// Keep this conversation's lane until the stage's close settles.
			self.turns.push(Box::pin(async move {
				closed.await;
				ended
			}));
			None
		}
	}
}
