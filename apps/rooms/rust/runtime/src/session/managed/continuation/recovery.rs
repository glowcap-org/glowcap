//! The asking workspace stages one pending direct turn before invoking its issuer.
use super::Session;
use crate::{Error, entropy::Entropy};
use rooms_application::content::session::records::continuation::{
	Attempt, AttemptId, Credential, Key, Next, Outcome, Route, Secret, Watch,
};
use rooms_glowcap::client::{
	Deadline, Tasks,
	direct::continuation::{ContinuationReply, RecoveredTurns, Redemption, Settlement, Verb},
	workspace::Workspace,
};
use std::num::NonZeroU64;

pub(in crate::session::managed) const BATCH_MS: u64 = 8_000;
const TURN_MS: u64 = 4_000;

pub enum Recovery {
	/// This route already has the grant's active credential. A watch retained
	/// on its earlier commit can be projected again without contacting the peer.
	Current(Option<Watch>),
	/// Both the activated successor and its watch have committed locally.
	Recovered(Watch),
	/// The issuer confirmed that this continuation has ended.
	Retired,
	/// No recovery result could be confirmed. Any unsettled attempt remains in
	/// private custody for a later observation of an admitted route.
	Deferred(Error),
}

impl Recovery {
	pub fn project(recovered: Vec<Self>) -> RecoveredTurns {
		let mut result = RecoveredTurns {
			watches: Vec::new(),
			retry: false,
		};
		for current in recovered {
			match current {
				Self::Current(Some(watch)) | Self::Recovered(watch) => result.watches.push(watch),
				Self::Deferred(_) => result.retry = true,
				Self::Current(None) | Self::Retired => {}
			}
		}
		result
	}
}

impl<P: Tasks + Deadline + Clone + 'static> Session<P> {
	/// Try the original admitted grant's pending turns on this exact route.
	/// The embedding supplies its own mediated workspace and grant witness.
	/// One turn can verify a prior route once and redeem this route once.
	pub(in crate::session::managed) async fn recover_direct_continuations<D: Deadline + Clone>(
		&self,
		workspace: &Workspace<D>,
		route: Route,
		original_grant: [u8; 33],
		entropy: &mut dyn Entropy,
		start: u64,
	) -> glowcap::Result<Vec<Recovery>> {
		let platform = &self.state.platform;
		let remaining = || BATCH_MS.saturating_sub(platform.monotonic_millis().saturating_sub(start));
		let timed_out = || Error::uncertain("direct continuation recovery timed out");
		let Some(keys) = platform
			.within(remaining(), self.direct_continuation_keys(original_grant, route))
			.await
		else {
			return Ok(vec![Recovery::Deferred(timed_out())]);
		};
		let keys = keys?;
		let count = keys.len();
		let mut recovered = Vec::with_capacity(count);
		for (index, key) in keys.into_iter().enumerate() {
			let remaining = remaining();
			if remaining == 0 {
				recovered.push(Recovery::Deferred(timed_out()));
				break;
			}
			// Give the remaining turns a fair share. A dropped observation
			// leaves any admitted stage available for exact retry.
			let result = platform
				.within(
					remaining.div_ceil((count - index) as u64).min(TURN_MS),
					self.recover_direct_turn(workspace, route, key, entropy),
				)
				.await
				.unwrap_or_else(|| Err(timed_out()));
			recovered.push(result.unwrap_or_else(Recovery::Deferred));
		}
		Ok(recovered)
	}

	async fn recover_direct_turn<D: Deadline + Clone>(
		&self,
		workspace: &Workspace<D>,
		route: Route,
		key: Key,
		entropy: &mut dyn Entropy,
	) -> Result<Recovery, Error> {
		let Some(mut retry) = self.direct_continuation(key.clone(), route).await? else {
			return Ok(Recovery::Retired);
		};
		if let Next::Verify(attempt) = retry.next {
			let request = redemption(&key, &retry.current, &attempt);
			let reply = workspace
				.redeem_direct_continuation(route, Verb::Verify, &request)
				.await?;
			let Some(outcome) = verified(reply, request.attempt.generation)? else {
				self.retire_direct_continuation(key).await?;
				return Ok(Recovery::Retired);
			};
			if !self.settle_direct_continuation(key.clone(), attempt, outcome).await? {
				return Ok(Recovery::Retired);
			}
			// The issuer has either rotated to the saved successor or fenced
			// the predecessor's ordinal. Re-admit the route after that write.
			let Some(current) = self.direct_continuation(key.clone(), route).await? else {
				return Ok(Recovery::Retired);
			};
			retry = current;
		}

		let attempt = match retry.next {
			Next::Current => return Ok(Recovery::Current(retry.watch)),
			Next::Stage(ordinal) => {
				let attempt = Attempt {
					route,
					ordinal,
					successor: successor(entropy, &retry.current.secret)?,
				};
				self.stage_direct_continuation(key.clone(), retry.current.generation, attempt.clone())
					.await?;
				attempt
			}
			Next::Resend(attempt) => attempt,
			Next::Verify(_) => return Err(Error::stale("direct continuation changed during recovery")),
		};
		let request = redemption(&key, &retry.current, &attempt);
		let reply = workspace
			.redeem_direct_continuation(route, Verb::Redeem, &request)
			.await?;
		let Some((generation, watch)) = redeemed(reply, request.attempt.generation)? else {
			self.retire_direct_continuation(key).await?;
			return Ok(Recovery::Retired);
		};
		let settled = self
			.settle_direct_continuation(
				key,
				attempt,
				Outcome::Accepted {
					generation,
					watch: Some(watch.clone()),
				},
			)
			.await?;
		Ok(if settled {
			Recovery::Recovered(watch)
		} else {
			Recovery::Retired
		})
	}
}

fn successor(entropy: &mut dyn Entropy, predecessor: &Secret) -> Result<Secret, Error> {
	let mut material = [0; 32];
	entropy.fill(&mut material).map_err(Error::platform)?;
	Secret::new(material)
		.filter(|secret| secret != predecessor)
		.ok_or_else(|| Error::platform_message("direct continuation entropy did not produce an independent successor"))
}

fn redemption(key: &Key, current: &Credential, attempt: &Attempt) -> Redemption {
	Redemption {
		turn: *key.turn(),
		attempt: AttemptId {
			generation: current.generation,
			ordinal: attempt.ordinal,
		},
		predecessor: current.secret.clone(),
		successor: attempt.successor.clone(),
	}
}

fn verified(reply: ContinuationReply, predecessor: NonZeroU64) -> Result<Option<Outcome>, Error> {
	match (reply.settlement, reply.watch) {
		(Settlement::Accepted(generation), None) if predecessor.checked_add(1) == Some(generation) => {
			Ok(Some(Outcome::Accepted {
				generation,
				watch: None,
			}))
		}
		(Settlement::CannotCommit(generation), None) if predecessor == generation => {
			Ok(Some(Outcome::CannotCommit(generation)))
		}
		(Settlement::Retired, None) => Ok(None),
		_ => Err(Error::uncertain("invalid direct continuation verification result")),
	}
}

fn redeemed(reply: ContinuationReply, predecessor: NonZeroU64) -> Result<Option<(NonZeroU64, Watch)>, Error> {
	match (reply.settlement, reply.watch) {
		(Settlement::Accepted(generation), Some(watch)) if predecessor.checked_add(1) == Some(generation) => {
			Ok(Some((generation, watch)))
		}
		(Settlement::Retired, None) => Ok(None),
		_ => Err(Error::uncertain("invalid direct continuation redemption result")),
	}
}

#[cfg(test)]
mod tests;
