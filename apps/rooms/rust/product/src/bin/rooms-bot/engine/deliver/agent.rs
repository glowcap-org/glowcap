//! The turn's agent line: the one entry that drives it until it settles or a
//! bound passes, over the same step machine that sends a reply.
use super::{Mode, drive};
use crate::bot::{
	engine::{Core, Step},
	error::Error,
	ledger::TurnId,
	rooms::Rooms,
};
use std::time::Duration;
use tokio::sync::watch;

/// How [`settle_agent_line`] ended.
#[derive(Debug, PartialEq, Eq)]
pub enum Settling {
	/// The agent line is posted, or the turn goes on without one.
	Settled,
	/// The bound passed with the line still posting. The ledger says where to
	/// resume.
	Pending,
	/// The stop signal ended the wait.
	Stopped,
}

/// Drive the agent line of turn `id` until it settles, or until `bound`
/// passes when one is given. With none, the wait lasts however long it takes,
/// because the session may be paused or away, and only a stop ends it. It is
/// the loop [`run`] and [`settle_sent`] use, held to the agent line.
pub async fn settle_agent_line<R: Rooms>(
	env: &Core<'_, R>,
	id: TurnId,
	stop: &mut watch::Receiver<bool>,
	bound: Option<Duration>,
) -> Result<Settling, Error> {
	let driving = drive(env, id, stop, Mode::AgentLine);
	let step = match bound {
		Some(bound) => match tokio::time::timeout(bound, driving).await {
			Ok(step) => step,
			Err(_) => return Ok(Settling::Pending),
		},
		None => driving.await,
	};
	match step? {
		Step::Stopped => Ok(Settling::Stopped),
		_ => Ok(Settling::Settled),
	}
}

#[cfg(test)]
mod tests;
