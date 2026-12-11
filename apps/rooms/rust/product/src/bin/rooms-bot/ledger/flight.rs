//! The line a turn has in flight: the agent line a turn posts when it begins
//! and the reply lines that follow it. The ledger keeps a turn's agent line
//! beside the rows, keyed by turn and absent when the turn has none, and
//! [`Ledger::in_flight`] is the one answer to which line a turn is sending
//! now. Every read and every write of that line's [`Attempt`] goes through it,
//! so the delivery machine (`engine/deliver.rs`) treats the agent line, a
//! rewrite of it, and an ordinary reply line the same way.
use super::{Attempt, Content, FILE, Ledger, MAX_REPLACED, Part, Phase, Replaced, TurnId, missing};
use crate::bot::{
	error::Error,
	rooms::{ConversationId, Does, LineLinks, Place, Spot},
	store::Store,
};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

/// The line a turn posts when it begins, with no text, carrying links. A turn
/// that has none is absent from the ledger's map, and one may still be begun.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "state", rename_all = "lowercase")]
pub enum AgentLine {
	/// Being posted under `operation`, whose send stands at `attempt`.
	Posting {
		operation: String,
		#[serde(default, skip_serializing_if = "LineLinks::is_empty")]
		links: LineLinks,
		/// Where the line belongs: opening the thread, in it, or the main
		/// stream.
		#[serde(default, skip_serializing_if = "Spot::is_main")]
		place: Spot,
		attempt: Attempt,
	},
	/// Posted, and the turn's first reply line rewrites line `line`. The
	/// reply's other lines belong at `replies`.
	Posted {
		line: u64,
		#[serde(default, skip_serializing_if = "Spot::is_main")]
		replies: Spot,
	},
	/// The turn goes on with no agent line. One may have posted with no number
	/// known, or the session refused it. Nothing posts another and nothing
	/// rewrites. The reply's lines belong at `replies`.
	Without {
		#[serde(default, skip_serializing_if = "Spot::is_main")]
		replies: Spot,
	},
}

/// Where the reply to a turn whose agent line is at `agent` belongs: the
/// thread the line is in, and the main stream for a line that opens one or
/// answers a main-stream mention.
fn replies(agent: Spot) -> Spot {
	match agent.0 {
		Place::In(word) => Spot(Place::In(word)),
		Place::Main | Place::Opens(_) | Place::DirectSession => Spot::default(),
	}
}

/// Which line of a turn is in flight.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Slot {
	/// The agent line.
	Agent,
	/// A line of the reply, where a rewrite of the agent line is the first.
	Reply,
}

/// The line a turn has in flight, as the ledger holds it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Flight {
	pub slot: Slot,
	pub conversation: ConversationId,
	pub operation: String,
	/// The text the line says. The agent line says none.
	pub text: String,
	pub does: Does,
	pub attempt: Attempt,
}

/// Move past the next line, which is settled.
fn settle_part(parts: &[Part], sent: &mut usize, attempt: &mut Attempt) -> Result<(), Error> {
	if *sent >= parts.len() {
		return Err(Error::state(FILE, "a reply has no line left to send"));
	}
	*sent += 1;
	*attempt = Attempt::Unsent;
	Ok(())
}

/// Whether each agent line belongs to an open turn, and a posting one to a turn
/// that has no reply line in flight beside it.
pub(super) fn validate(agent: &BTreeMap<TurnId, AgentLine>, rows: &BTreeMap<TurnId, Phase>) -> Result<(), Error> {
	for (id, line) in agent {
		let fits = match (rows.get(id), line) {
			(Some(Phase::Running { .. }), _) => true,
			(Some(Phase::Sending { attempt, .. }), AgentLine::Posting { .. }) => !attempt.is_sent(),
			(Some(Phase::Sending { .. }), _) => true,
			_ => false,
		};
		if !fits {
			return Err(Error::unreadable(FILE, "an agent line does not belong to an open turn"));
		}
	}
	Ok(())
}

impl Ledger {
	/// The agent line of turn `id`, or none when it has none.
	pub fn agent_line(&self, id: TurnId) -> Option<&AgentLine> {
		self.agent.get(&id)
	}

	/// Begin the agent line of a running turn that has none, carrying `links`
	/// and belonging at `place`, and make that durable, since the send follows. A turn that already has
	/// one, or is not running, is refused. A record that cannot be made
	/// durable is answered with the failure and leaves memory as it was.
	pub fn begin_agent_line(
		&mut self,
		store: &Store,
		id: TurnId,
		operation: String,
		links: LineLinks,
		place: Spot,
	) -> Result<(), Error> {
		let before = self.clone();
		self.commit(store, |next| {
			if !next.rows.get(&id).ok_or_else(missing)?.is_running() {
				return Err(Error::state(FILE, "an agent line began for a turn that is not running"));
			}
			if next.agent.contains_key(&id) {
				return Err(Error::state(FILE, "an agent line began for a turn that has one"));
			}
			next.agent.insert(
				id,
				AgentLine::Posting {
					operation,
					links,
					place,
					attempt: Attempt::Unsent,
				},
			);
			Ok(())
		})?;
		if let Err(error) = self.durable(store) {
			*self = before;
			self.unsettled = true;
			return Err(error);
		}
		Ok(())
	}

	/// The line turn `id` has in flight now. While its agent line is posting
	/// that is the line, whatever the turn's phase. Otherwise a sending turn's
	/// next reply line is, and the first reply line of a turn whose agent line
	/// is posted rewrites it. Every other reply line is a say.
	pub fn in_flight(&self, id: TurnId) -> Option<Flight> {
		let phase = self.rows.get(&id)?;
		let conversation = phase.conversation()?.clone();
		if let Some(AgentLine::Posting {
			operation,
			links,
			place,
			attempt,
		}) = self.agent.get(&id)
		{
			return Some(Flight {
				slot: Slot::Agent,
				conversation,
				operation: operation.clone(),
				text: String::new(),
				does: Does::Say {
					links: links.clone(),
					place: *place,
				},
				attempt: attempt.clone(),
			});
		}
		let Phase::Sending {
			parts, sent, attempt, ..
		} = phase
		else {
			return None;
		};
		let part = parts.get(*sent)?;
		let (conversation, does) = match self.reply_route(id) {
			Some(route) => (ConversationId::new(route.conversation()), Does::plain()),
			None => (
				conversation,
				match (*sent, self.agent.get(&id)) {
					(0, Some(AgentLine::Posted { line, .. })) => Does::Rewrite { line: *line },
					(_, Some(AgentLine::Posted { replies, .. } | AgentLine::Without { replies })) => {
						Does::placed(replies.0)
					}
					_ => Does::plain(),
				},
			),
		};
		Some(Flight {
			slot: Slot::Reply,
			conversation,
			operation: part.operation.clone(),
			text: part.text.clone(),
			does,
			attempt: attempt.clone(),
		})
	}

	/// The attempt of the line in flight, which is the agent line's while it
	/// posts and the next reply line's otherwise.
	fn attempt_mut(&mut self, id: TurnId) -> Result<&mut Attempt, Error> {
		if matches!(self.agent.get(&id), Some(AgentLine::Posting { .. })) {
			return match self.agent.get_mut(&id) {
				Some(AgentLine::Posting { attempt, .. }) => Ok(attempt),
				_ => Err(missing()),
			};
		}
		match self.rows.get_mut(&id) {
			Some(Phase::Sending { attempt, .. }) => Ok(attempt),
			Some(_) => Err(Error::state(FILE, "a send was recorded for a turn that is not sending")),
			None => Err(missing()),
		}
	}

	/// Record that the line in flight is settled: kept, released, or given up
	/// on without being sent again. A settled agent line becomes posted with
	/// `number`, or without when the number is unknown, and a reply line
	/// moves the turn to the next.
	pub fn part_sent(&mut self, store: &Store, id: TurnId, number: Option<u64>) -> Result<(), Error> {
		self.commit(store, |next| next.settle(id, number))
	}

	fn settle(&mut self, id: TurnId, number: Option<u64>) -> Result<(), Error> {
		if matches!(self.agent.get(&id), Some(AgentLine::Posting { .. })) {
			let Some(AgentLine::Posting { place, .. }) = self.agent.get(&id) else {
				return Err(missing());
			};
			let replies = replies(*place);
			let settled = number.map_or(AgentLine::Without { replies }, |line| AgentLine::Posted {
				line,
				replies,
			});
			self.agent.insert(id, settled);
			return Ok(());
		}
		match self.rows.get_mut(&id) {
			Some(Phase::Sending {
				parts, sent, attempt, ..
			}) => settle_part(parts, sent, attempt),
			Some(_) => Err(Error::state(FILE, "a send was recorded for a turn that is not sending")),
			None => Err(missing()),
		}
	}

	/// Record that the line in flight is settled by its echo while another
	/// access holds its receipt, and keep `line` beside the turns until the
	/// session says who holds it. One write holds both, so a restart never has
	/// the line settled without its record. A record past [`MAX_REPLACED`]
	/// cannot come from a session that holds at most that many receipts, and
	/// the oldest record is dropped to make room and returned, because a
	/// delivery that could not settle would wait forever. An agent line
	/// settled this way has no number known, so the turn goes on without it.
	pub fn part_replaced(&mut self, store: &Store, id: TurnId, line: Replaced) -> Result<Option<Replaced>, Error> {
		self.commit(store, |next| {
			next.settle(id, None)?;
			next.replaced.retain(|held| held.operation != line.operation);
			next.replaced.push(line);
			Ok((next.replaced.len() > MAX_REPLACED).then(|| next.replaced.remove(0)))
		})
	}

	/// Record where the send of the line in flight stands. A base, once
	/// recorded for an operation, never changes, and a line settled without
	/// being kept never goes back to being sent.
	pub fn attempt(&mut self, store: &Store, id: TurnId, next: Attempt) -> Result<(), Error> {
		self.commit(store, |this| {
			let attempt = this.attempt_mut(id)?;
			if !attempt.reaches(&next) {
				return Err(Error::state(
					FILE,
					"a send moved to a base or a stage its operation cannot reach",
				));
			}
			*attempt = next;
			Ok(())
		})
	}

	/// Give the line in flight a new operation, after the session committed
	/// nothing for the one it was sent under.
	pub fn reissue(&mut self, store: &Store, id: TurnId, operation: String) -> Result<(), Error> {
		self.commit(store, |next| {
			if !matches!(next.attempt_mut(id)?, Attempt::Sent { .. }) {
				return Err(Error::state(
					FILE,
					"a line was given a new operation it was never sent under",
				));
			}
			match next.agent.get_mut(&id) {
				Some(AgentLine::Posting {
					operation: held,
					attempt,
					..
				}) => {
					*held = operation;
					*attempt = Attempt::Unsent;
				}
				_ => {
					let Some(Phase::Sending {
						parts, sent, attempt, ..
					}) = next.rows.get_mut(&id)
					else {
						return Err(missing());
					};
					parts.get_mut(*sent).ok_or_else(missing)?.operation = operation;
					*attempt = Attempt::Unsent;
				}
			}
			Ok(())
		})
	}

	/// Record that the session refused for good the rewrite of the agent line
	/// the first reply line is. The turn goes on without an agent line, and
	/// the same text goes out as an ordinary line under `operation`.
	pub fn rewrite_refused(&mut self, store: &Store, id: TurnId, operation: String) -> Result<(), Error> {
		self.commit(store, |next| {
			let Some(AgentLine::Posted { replies, .. }) = next.agent.get(&id) else {
				return Err(Error::state(
					FILE,
					"a rewrite was refused for a turn with no posted line",
				));
			};
			let replies = *replies;
			let Some(Phase::Sending {
				parts,
				sent: 0,
				attempt,
				..
			}) = next.rows.get_mut(&id)
			else {
				return Err(Error::state(
					FILE,
					"a rewrite was refused for a turn not sending its first line",
				));
			};
			if !matches!(attempt, Attempt::Unsent | Attempt::Sent { .. }) {
				return Err(Error::state(FILE, "a rewrite was refused after the session took it"));
			}
			parts.get_mut(0).ok_or_else(missing)?.operation = operation;
			*attempt = Attempt::Unsent;
			next.agent.insert(id, AgentLine::Without { replies });
			Ok(())
		})
	}

	/// Replace the lines not yet sent with one failure line. A line already
	/// sent is replaced only on the session's answer that its operation did
	/// not post: a refusal of its first send, or, after a refused resend, a
	/// look that finds no receipt and a complete read that finds no echo. So a
	/// line that may have posted is never replaced. The agent line is never
	/// replaced this way, because it never fails its turn.
	pub fn fail_rest(&mut self, store: &Store, id: TurnId, part: Part) -> Result<(), Error> {
		self.commit(store, |next| {
			if matches!(next.agent.get(&id), Some(AgentLine::Posting { .. })) {
				return Err(Error::state(FILE, "a failure line replaced a turn's agent line"));
			}
			let Some(Phase::Sending {
				parts,
				sent,
				attempt,
				content,
				..
			}) = next.rows.get_mut(&id)
			else {
				return Err(Error::state(FILE, "a send was recorded for a turn that is not sending"));
			};
			if !matches!(attempt, Attempt::Unsent | Attempt::Sent { .. }) {
				return Err(Error::state(FILE, "a settled line was replaced by a failure line"));
			}
			parts.truncate(*sent);
			parts.push(part);
			*attempt = Attempt::Unsent;
			*content = Content::Failure;
			Ok(())
		})
	}

	/// The operations of the lines the session may hold a receipt of: one per
	/// turn, its line in flight once it was sent.
	pub fn sent(&self) -> Vec<String> {
		self.rows
			.keys()
			.filter_map(|id| self.in_flight(*id))
			.filter(|flight| flight.attempt.is_sent())
			.map(|flight| flight.operation)
			.collect()
	}
}

#[cfg(test)]
mod tests;
