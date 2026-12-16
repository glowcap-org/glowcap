//! Room standing and member profiles follow saved intent through the
//! membership's exact source. One bounded pending command survives
//! interruption. An acknowledged value is never redispatched on unrelated
//! workspace changes.
//!
//! Every change holds one of the session's membership places from its send
//! until its outcome settles (`places`), so stalled rooms leave the person's
//! posts a place. A change whose outcome reads unknown has its receipt
//! released, so it holds no place in the session's request list. The current value is sent again
//! under a new operation on the first call the room delivers to the
//! membership's inbox once the gap since the loss has passed, which shows the
//! room answers again. A delivery inside the gap reads nothing and leaves the
//! resend to the next one. The gap doubles with each loss in a row, so a room
//! that stalls every change holds a request place only part of the time
//! (`rate_retry::Paced`). A newer value is sent at once. A room that stays
//! silent receives nothing more. The session retries only a failed
//! membership, and this one stays ready, so the room's own traffic or a newer
//! value is what moves it.
//! The resend is safe because the room keeps one current value per seat, so
//! sending it again restates it. Calls to one seat arrive in the order they
//! were sent, so an older value never lands after a newer one, and the seat
//! ends with the connection that carried them.
use super::*;
use crate::session::managed::awaited::Sent;
use rooms_application::{
	content::session::requirements,
	room::profile::MemberProfile,
	session::command::{Effect, Route},
};
use rooms_glowcap::client::workspace::{Command, Snapshot};

#[cfg(test)]
#[cfg(not(target_arch = "wasm32"))]
mod tests;

enum Preference {
	Standing(String),
	Profile(MemberProfile),
}
/// The one submitted change and the command that carries it, with the
/// session's wait on its receipt. Dropping this value ends the wait.
struct Pending<P> {
	preference: Preference,
	sent: Rc<Sent<Command<P>>>,
	/// The operation the change is sent under.
	id: String,
	/// The membership place a background change holds until its receipt
	/// settles or is released.
	place: Option<places::Place>,
}
/// A pending change its ending worker gives up: its command, its operation,
/// and any place it holds until its receipt is released.
pub(super) type Abandoned<P> = (Rc<Sent<Command<P>>>, String, Option<places::Place>);
/// Retain the last sent bounded preferences and at most one submitted change.
/// Forgetting either would resend unchanged preferences or send newer intent
/// beside an operation still in flight. A value is unconfirmed once a change
/// of it was released with its outcome unknown. Evidence that the room
/// answers clears it to none, so the next pass sends the current value even
/// if equal.
/// One Rc shell lends the exact Command to waits while this owner keeps it.
/// Worker.submission owns actual admission. Existing membership and effect
/// limits bound the population. Empty standing allocates no string backing.
pub(super) struct Preferences<P> {
	away: Option<String>,
	profile: Option<MemberProfile>,
	unconfirmed: Unconfirmed,
	generation: u64,
	pending: Option<Pending<P>>,
	/// The place a room's delivery admitted for the resend about to be sent.
	resend: Option<places::Place>,
}
impl<P> Preferences<P> {
	/// Take the pending change's command once its worker reads no receipt
	/// again. Dropping it ends the session's wait on that receipt.
	pub(super) fn abandon(&mut self) -> Option<Abandoned<P>> {
		self.pending
			.take()
			.map(|pending| (pending.sent, pending.id, pending.place))
	}
	/// Drop the pending change, whose receipt was released with its outcome
	/// unknown, and keep its value as sent and unconfirmed.
	fn release_unknown(&mut self) {
		match self.pending.take().map(|pending| pending.preference) {
			Some(Preference::Standing(value)) => {
				self.away = Some(value);
				self.unconfirmed.standing = true;
			}
			Some(Preference::Profile(value)) => {
				self.profile = Some(value);
				self.unconfirmed.profile = true;
			}
			None => {}
		}
	}
	/// Whether a released change waits for evidence that the room answers.
	pub(super) fn unconfirmed(&self) -> bool {
		self.unconfirmed.standing || self.unconfirmed.profile
	}
	/// The room answers again or a retry reaches the worker, so every unconfirmed
	/// value is sent again on the next pass. `place` is the membership place
	/// the room's delivery took, which the next change sent holds.
	pub(super) fn resend_unconfirmed(&mut self, place: Option<places::Place>) {
		self.resend = place;
		if core::mem::take(&mut self.unconfirmed.standing) {
			self.away = None;
		}
		if core::mem::take(&mut self.unconfirmed.profile) {
			self.profile = None;
		}
	}
	/// Give back a membership place that no resend was sent under.
	pub(super) fn give_back_resend(&mut self) {
		self.resend = None;
	}
	/// Record `preference` as the room's acknowledged value.
	fn acknowledge(&mut self, preference: Preference) {
		match preference {
			Preference::Standing(value) => {
				self.away = Some(value);
				self.unconfirmed.standing = false;
			}
			Preference::Profile(value) => {
				self.profile = Some(value);
				self.unconfirmed.profile = false;
			}
		}
	}
}
/// Which last sent values were released with their outcome unknown.
#[derive(Default)]
struct Unconfirmed {
	standing: bool,
	profile: bool,
}
impl<P> Default for Preferences<P> {
	fn default() -> Self {
		Self {
			away: Some(String::new()),
			profile: Some(MemberProfile::default()),
			unconfirmed: Unconfirmed::default(),
			generation: 0,
			pending: None,
			resend: None,
		}
	}
}
impl<P: Tasks + Deadline + Clone + 'static> Worker<P> {
	/// Consume the wake's owned snapshot for selection and preferences together.
	/// Nothing is cached between wakes. A pending command discards that input:
	/// after settlement or a proved conflict, only a fresh read may select intent.
	/// A change for what the person started is sent from their `side`, and
	/// background work waits for a membership place.
	pub(super) async fn apply_preferences(
		&mut self,
		operation: &str,
		mut snapshot: Option<Snapshot>,
		side: places::Side,
	) -> Result<bool> {
		let workspace::InboxSelection::Room { id, .. } = &self.selected else {
			return Ok(true);
		};
		let id = id
			.text()
			.as_str()
			.ok_or_else(|| Error::invalid("invalid preference room"))?
			.to_owned();
		let mut conflicts = 0;
		if self.preferences.pending.is_some() {
			snapshot.take();
		}
		'intent: loop {
			if self.preferences.pending.is_none() {
				let snapshot = match snapshot.take() {
					Some(snapshot) => snapshot,
					None => {
						let workspace = self.workspace.clone();
						let owner = self.writer.root()?;
						let Some(snapshot) = self
							.stage(|| async { workspace.owner_snapshot(&owner).await.map_err(Error::from) })
							.await?
						else {
							return Ok(false);
						};
						snapshot
					}
				};
				if !self.selected.matches(&snapshot.intent) {
					return Ok(false);
				}
				let Some(Lease::Room(seat)) = self.lease else {
					return Ok(false);
				};
				let Some(room) = snapshot.intent.room(&id).filter(|room| room.seat == Some(seat)) else {
					return Ok(false);
				};
				let reason = snapshot
					.intent
					.room_standing(&id)
					.and_then(|value| value.text().as_str())
					.ok_or_else(|| Error::closed("preference room was retired"))?;
				// An observer seat keeps its standing in intent and never sends it.
				let speaks = self
					.retirement
					.as_ref()
					.and_then(|owner| owner.profile.as_ref())
					.is_some_and(|(profile, _)| profile.speaks(seat));
				let (preference, verb, args) = if speaks && self.preferences.away.as_deref() != Some(reason) {
					(
						Preference::Standing(reason.to_owned()),
						"setRoomAway",
						vec![id.clone(), reason.into()],
					)
				} else if self.preferences.profile.as_ref() != Some(&room.profile)
					&& self
						.retirement
						.as_ref()
						.filter(|owner| !owner.room_ended.get())
						.and_then(|owner| owner.profile.as_ref())
						.is_some_and(|(profile, _)| profile.supports(seat))
				{
					// The exact source which joined this room carries the saved
					// declaration only while it holds what applying this one
					// requires: any access that speaks as the member may say it is
					// a bot, and every other kind is the owner's.
					let workspace = self.workspace.clone();
					let Some(access) = self
						.stage(|| async { workspace.describe_access().await.map_err(Error::from) })
						.await?
					else {
						return Ok(false);
					};
					let carries =
						requirements::command(Route::Effect(Effect::ApplyRoomProfile)).is_some_and(|required| {
							match access.view() {
								loam::UseDescription::Active(source) => required
									.workspace
									.iter()
									.chain([&requirements::room_profile(room.profile.kind)])
									.all(|needed| source.effective.permissions().any(|held| held == needed.key())),
								_ => false,
							}
						});
					if !carries {
						self.rate_retry.reset();
						return Ok(true);
					}
					let expected =
						serde_json::to_string(&seat).map_err(|_| Error::invalid("invalid profile seat coordinate"))?;
					(
						Preference::Profile(room.profile.clone()),
						"applyRoomProfile",
						vec![
							id.clone(),
							expected,
							room.profile.kind.as_str().into(),
							room.profile.about().into(),
						],
					)
				} else {
					// Confirmed current intent ends this recovery incident. A later
					// refusal gets its own finite window; pending retries cannot reset it.
					self.rate_retry.reset();
					return Ok(true);
				};
				self.preferences.generation = self
					.preferences
					.generation
					.checked_add(1)
					.ok_or_else(|| Error::exhausted("preference operation space exhausted"))?;
				let id = format!("{operation}:preference:{}", self.preferences.generation);
				// A resend holds the place its delivery took. Any other
				// background change waits for a free one.
				let place = match (self.preferences.resend.take(), side) {
					(Some(place), _) => Some(place),
					(None, places::Side::Person) => None,
					(None, places::Side::Background) => match self.place().await {
						Some(place) => Some(place),
						None => return Ok(false),
					},
				};
				let command = self
					.workspace
					.prepare_command(&id, snapshot.revision, verb, &args)
					.await
					.map_err(Error::from)?;
				// A delivery after this send shows the room answers it.
				self.heard.borrow_and_update();
				self.preferences.pending = Some(Pending {
					preference,
					sent: Rc::new(Sent::new(command, self.awaited.wait(&id))),
					id,
					place,
				});
			}
			let sent = self
				.preferences
				.pending
				.as_ref()
				.ok_or_else(|| Error::closed("preference command is not retained"))?
				.sent
				.clone();
			self.submission.get_or_insert_with(|| sent.command().start_submission());
			let admitted = loop {
				let outcome = tokio::select! {
					biased;
					_ = self.stopping.changed() => return Ok(false),
					outcome = self.submission.as_mut().ok_or_else(|| Error::closed("room preference admission is not owned"))?.within(
						&self.platform, rooms_application::room::authority::REQUEST_TIMEOUT_MS) => outcome,
				};
				match outcome {
					Some(Ok(status)) => {
						self.submission.take();
						break status;
					}
					Some(Err(failure)) => {
						self.submission.take();
						if !self.failed(Error::from(failure)).await? {
							return Ok(false);
						}
						self.submission = Some(sent.command().start_submission());
					}
					None => {
						if !self
							.failed(Error::uncertain("room preference admission remains pending"))
							.await?
						{
							return Ok(false);
						}
					}
				}
			};
			if admitted == EffectStatus::Conflict {
				self.preferences.pending.take();
				conflicts += 1;
				if conflicts == 4 {
					return Err(Error::stale("room preference admission repeatedly conflicted"));
				}
				continue;
			}
			loop {
				let Some(status) = self
					.stage(|| async { sent.status().await.map_err(Error::from) })
					.await?
				else {
					return Ok(false);
				};
				match status {
					EffectStatus::Committed => break,
					EffectStatus::Unsent => {
						// Confirmed absence permits a new command, but never a
						// replay of this obsolete preference. Forgetting it ends
						// the wait on its terminal receipt, which then leaves the
						// replay window in its turn. Intent is read again after
						// the worker's cancellable cooldown.
						let failure = sent
							.result()
							.await
							.err()
							.map(Error::from)
							.unwrap_or_else(|| Error::uncertain("Room preference was not sent"));
						drop(sent);
						self.preferences.pending.take();
						if !self.failed(failure).await? {
							return Ok(false);
						}
						self.ready.send_replace(self.live.then_some(Ok(())));
						continue 'intent;
					}
					EffectStatus::Pending => {
						if !self.changed().await? {
							return Ok(false);
						}
					}
					_ => match self.release(&sent).await? {
						None => return Ok(false),
						Some(false) => {}
						Some(true) => {
							// The released receipt holds nothing, so only the room
							// knows which value it applied. Intent is read again,
							// and a newer value is sent. The same value is sent
							// again when the room next delivers, and the membership
							// stays ready because its seat still works.
							drop(sent);
							self.preferences.release_unknown();
							self.resends.released(self.platform.monotonic_millis());
							continue 'intent;
						}
					},
				}
			}
			let confirmed = self
				.preferences
				.pending
				.take()
				.ok_or_else(|| Error::closed("confirmed room preference is not retained"))?
				.preference;
			self.preferences.acknowledge(confirmed);
			// The next loss starts its gap from one retry delay again.
			self.resends.reset();
			// A newer preference may have arrived while this receipt settled.
		}
	}
}
