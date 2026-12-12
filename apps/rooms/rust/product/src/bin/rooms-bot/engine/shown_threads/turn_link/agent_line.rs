//! Reconcile a queued turn view with its exact agent-line delivery receipt.
use super::{Env, Rooms, Shared, Turn, TurnId};
use crate::bot::{error::Error, ledger::AgentLine};
use rooms_application::agents::thread::Asked;

pub(super) type Source = (Asked, AgentNumber);

pub(super) enum AgentNumber {
	Pending,
	Settled(Option<u64>),
}

fn agent_number(line: Option<&AgentLine>) -> AgentNumber {
	match line {
		Some(AgentLine::Posting { .. }) => AgentNumber::Pending,
		Some(AgentLine::Posted { line, .. }) => AgentNumber::Settled(Some(*line)),
		_ => AgentNumber::Settled(None),
	}
}

pub(super) fn source<R: Rooms>(env: &Env<'_, R>, id: TurnId) -> Source {
	let ledger = env.ledger.borrow();
	(ledger.asked(id), agent_number(ledger.agent_line(id)))
}

fn awaiting_receipt(shared: &mut Shared, id: TurnId) -> Option<&mut Turn> {
	shared
		.waiting
		.iter_mut()
		.filter_map(|view| view.turn.as_mut())
		.find(|turn| turn.id == id && matches!(turn.source.1, AgentNumber::Pending))
}

/// Only the turn's queued publication can use its eventual receipt. An
/// earlier route inspection or a displaced view removes that opportunity.
pub(in crate::bot::engine) fn settle_line<R: Rooms>(env: &Env<'_, R>, id: TurnId) -> Result<(), Error> {
	let mut shared = env.shown_threads.shared.borrow_mut();
	let Some(turn) = awaiting_receipt(&mut shared, id) else {
		return Ok(());
	};
	let mut ledger = env.ledger.borrow_mut();
	let number = agent_number(ledger.agent_line(id));
	if matches!(number, AgentNumber::Settled(_)) {
		ledger.durable(env.store)?;
		turn.source.1 = number;
		env.shown_threads.news.notify_one();
	}
	Ok(())
}
