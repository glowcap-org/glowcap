//! How a room is reached: opened by name, entered by name or publication,
//! reached through a durable link, or claimed through an invitation. An
//! entrance is what the adapter's room actor holds, and `seating` seats a
//! member through it.
use super::{
	InvitationKey, MAX_ROOMS_PER_CREATOR, Refusal, RoomKey, Rooms, numbering,
	state::{Room, folded},
};
use crate::{
	directory::{creation::RecoveryKey, registration::Id},
	failure::FailureCode,
	room::{
		policy::{MembershipKind, RoomPolicy},
		subject::Subject,
	},
	server::links::Authority,
};
use alloc::{collections::BTreeSet, format, string::String, vec::Vec};

/// What keeps an entrance open. Checked on every verb, because a room
/// reference outlives the conditions it was minted under.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Gate {
	Always,
	/// The room is listed and its public name offers entry, or it is empty
	/// and waits for the people who were in it.
	Public,
	/// A managed room's public entrance, retired by a policy change.
	Managed {
		id: String,
		generation: u64,
	},
	/// A durable link, retired by its revocation.
	Link {
		name: String,
		generation: u64,
	},
	/// One claim through an invitation, spent by its first subscribe.
	Invitation(InvitationKey),
}

/// A room entrance reference's standing: which stable room it names, the
/// durable name needed to reconstitute the live room, the membership it offers,
/// and what keeps the entrance open.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Entrance {
	pub room: RoomKey,
	/// The durable name a link entrance rebuilds the room from.
	pub durable: Option<String>,
	pub kind: MembershipKind,
	pub gate: Gate,
}

/// What `openManaged` answers beside the room: the bootstrap that mints the
/// room's authorities, once.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Bootstrap {
	pub name: String,
	pub managed: Option<(String, RoomPolicy)>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Opening {
	pub entrance: Entrance,
	pub bootstrap: Option<Bootstrap>,
}

/// What `open` and `openManaged` ask for.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Open<'a> {
	pub name: &'a str,
	pub policy: RoomPolicy,
	/// A managed room's opaque id, or a private room's recovery key.
	pub recovery: Option<&'a str>,
	/// Whether the opener also wants the manager bootstrap.
	pub managed: bool,
}

/// Identities the adapter draws for a room that may be created.
pub struct Fresh {
	pub entry_id: Id,
	pub private_key: RecoveryKey,
}

/// Whether `policy` lets the public in as `kind`.
fn offers(policy: RoomPolicy, kind: MembershipKind) -> bool {
	policy.is_listed() && policy.public_membership() == Some(kind)
}

pub(super) fn closed() -> Refusal {
	Refusal::coded(FailureCode::NoSuchRoom, "this room is no longer open")
}

impl<C: Copy + Ord, R: Clone> Rooms<C, R> {
	/// Whether `entrance` would seat a caller who is not in the room.
	pub fn offered(&self, entrance: &Entrance, authority: &Authority) -> bool {
		match &entrance.gate {
			Gate::Always => true,
			Gate::Public => match self.rooms.get(&entrance.room) {
				Some(room) => offers(room.policy, entrance.kind),
				None => entrance.durable.is_some() && self.vacant.until(&entrance.room).is_some(),
			},
			// A generation counts one registration's changes and starts
			// again when a forgotten room is registered again, so the
			// entrance must also be what the room offers the public now.
			Gate::Managed { id, generation } => authority
				.managed_room(id)
				.is_some_and(|room| room.generation == *generation && offers(room.policy, entrance.kind)),
			Gate::Link { name, generation } => authority.room_link_generation_is_current(name, *generation),
			Gate::Invitation(key) => self
				.invitations
				.get(key)
				.is_some_and(|invitation| invitation.admission.is_open()),
		}
	}

	/// Whether `entrance` still answers `connection`. A member seated with
	/// this entrance's kind passes a gate that is no longer offered, so the
	/// room does not eject them. A seat of another kind does not pass. A
	/// spent invitation answers only the seat it admitted.
	pub fn gate_open(&self, connection: C, entrance: &Entrance, authority: &Authority) -> bool {
		self.offered(entrance, authority)
			|| self.rooms.get(&entrance.room).is_some_and(|room| {
				room.member_of(connection).is_some_and(|member| {
					member.kind == entrance.kind
						&& match &entrance.gate {
							Gate::Invitation(key) => member.admitted == Some(*key),
							_ => true,
						}
				})
			})
	}

	pub(super) fn register_room(&mut self, room: Room<C, R>) -> Result<(), Refusal> {
		self.may_own_another(room.lifetime_owner)?;
		let listed = room.policy.is_listed();
		let public = folded(&room.name);
		if listed && self.public_name_taken(&room.name) {
			return Err(Refusal::coded(
				FailureCode::RoomExists,
				format!("room \"{}\" already exists", room.name),
			));
		}
		if listed {
			self.public.insert(public, room.key.clone());
			self.by_entry.insert(room.entry_id.as_str().into(), room.key.clone());
		}
		*self.per_owner.entry(room.lifetime_owner).or_default() += 1;
		self.numbering.room_live(&room.key);
		self.rooms.insert(room.key.clone(), room);
		Ok(())
	}

	/// Whoever opens an empty room again is who it waits for, so the earlier
	/// opener's connection no longer ends it.
	fn adopt_room(&mut self, key: &RoomKey, opener: C) -> Result<(), Refusal> {
		if self.rooms.get(key).is_none_or(|room| room.lifetime_owner == opener) {
			return Ok(());
		}
		self.may_own_another(opener)?;
		if let Some(room) = self.rooms.get_mut(key) {
			let earlier = core::mem::replace(&mut room.lifetime_owner, opener);
			*self.per_owner.entry(opener).or_default() += 1;
			self.disown_room(earlier);
		}
		Ok(())
	}
	fn may_own_another(&self, opener: C) -> Result<(), Refusal> {
		if self
			.per_owner
			.get(&opener)
			.is_some_and(|held| *held >= MAX_ROOMS_PER_CREATOR)
		{
			return Err(Refusal::coded(
				FailureCode::TooManyRooms,
				format!("this connection already has {MAX_ROOMS_PER_CREATOR} rooms open"),
			));
		}
		Ok(())
	}
	/// One room fewer counts against the connection that opened it.
	pub(super) fn disown_room(&mut self, opener: C) {
		if let Some(held) = self.per_owner.get_mut(&opener) {
			*held -= 1;
			if *held == 0 {
				self.per_owner.remove(&opener);
			}
		}
	}

	#[allow(clippy::too_many_arguments)]
	pub(super) fn make_room(
		&mut self,
		name: &str,
		key: RoomKey,
		policy: RoomPolicy,
		owner: C,
		entry_id: Id,
		subject: Subject,
		authority: &Authority,
	) -> Result<Room<C, R>, Refusal> {
		self.not_being_forgotten(&key)?;
		let files = self.files.room().map_err(Refusal::plain)?;
		let kept_next = self
			.history
			.as_ref()
			.map_or(1, |history| history.next_line(key.as_str()));
		let line_numbers = self.numbering.range(&key, kept_next);
		let retain_numbering = numbering::publication(&key, authority);
		let owned = authority.owned_name(key.durable_name()).is_some();
		let threads = self
			.history
			.as_ref()
			.map(|history| history.threads(key.as_str()))
			.unwrap_or_default();
		Ok(Room {
			entry_id,
			name: name.into(),
			key,
			policy,
			members: Vec::new(),
			authors: Default::default(),
			invitations: BTreeSet::new(),
			lines: BTreeSet::new(),
			lifetime_owner: owner,
			dropped: Default::default(),
			line_numbers,
			retain_numbering,
			owned,
			threads,
			subject,
			files,
		})
	}

	/// `open` and `openManaged`: a new room, or the same managed room again
	/// under its recovery key.
	pub fn open(
		&mut self,
		connection: C,
		request: Open<'_>,
		fresh: Fresh,
		authority: &Authority,
		now: u64,
	) -> Result<Opening, Refusal> {
		let Open {
			name,
			policy,
			recovery,
			managed,
		} = request;
		if let Some(refusal) = super::room_name_refusal(name) {
			return Err(refusal);
		}
		if let Some(recovery) = recovery
			&& !RecoveryKey::accepts(recovery)
		{
			return Err(Refusal::plain("a private room recovery key is invalid"));
		}
		if let Some(recovery) = recovery {
			self.not_being_forgotten(&RoomKey::managed(recovery))?;
		}
		let differs =
			|| Refusal::plain("this room is recorded with another name or policy, and its manager changes them");
		// A managed room opens as the authority records it, live or not.
		if let Some(held) = recovery.and_then(|recovery| authority.managed_room(recovery))
			&& (held.name != name || held.policy != policy)
		{
			return Err(differs());
		}
		let key = match recovery {
			Some(recovery) => RoomKey::managed(recovery),
			None if policy.is_listed() => RoomKey::public(name),
			None => RoomKey::managed(fresh.private_key.as_str()),
		};
		// A public room is opened once, and entered from then on.
		let opened = key.is_public() && (self.rooms.contains_key(&key) || authority.room_link_active(name));
		if policy.is_listed() && (opened || self.listed_name_taken(name, Some(&key), authority)) {
			return Err(Refusal::coded(
				FailureCode::RoomExists,
				format!("room \"{name}\" already exists"),
			));
		}
		let bootstrap = |key: &RoomKey| {
			managed.then(|| Bootstrap {
				name: key.as_str().into(),
				managed: Some((name.into(), policy)),
			})
		};
		if recovery.is_some()
			&& let Some(recovered) = self.rooms.get(&key)
		{
			if recovered.name != name || recovered.policy != policy {
				return Err(differs());
			}
			if recovered.members.is_empty() {
				self.adopt_room(&key, connection)?;
				self.await_opener(&key, now);
			}
			return Ok(Opening {
				bootstrap: bootstrap(&key),
				entrance: Entrance {
					room: key,
					durable: None,
					kind: MembershipKind::Participant,
					gate: Gate::Always,
				},
			});
		}
		// A private room's subject follows its recovery key; a public room's, its name.
		let durable = if key.is_public() { name } else { key.as_str() };
		let subject = authority.subject(durable).cloned().unwrap_or_default();
		let room = self.make_room(
			name,
			key.clone(),
			policy,
			connection,
			fresh.entry_id,
			subject,
			authority,
		)?;
		self.register_room(room)?;
		self.await_opener(&key, now);
		Ok(Opening {
			entrance: Entrance {
				room: key.clone(),
				durable: None,
				kind: MembershipKind::Participant,
				gate: Gate::Always,
			},
			bootstrap: bootstrap(&key),
		})
	}

	/// `enter`: a live listed room, a managed or durable name this server
	/// answers for, or a public room that waits for whoever returns.
	pub fn enter(&self, name: &str, authority: &Authority) -> Result<Entrance, Refusal> {
		if name.is_empty() {
			return Err(Refusal::plain("enter needs one room name"));
		}
		let invite_only = |shown: &str| {
			Refusal::coded(
				FailureCode::NoSuchRoom,
				format!("room \"{shown}\" is invite-only; use an invitation or room link"),
			)
		};
		if let Some(key) = self.public.get(&folded(name)) {
			let room = &self.rooms[key];
			if room.policy.public_membership().is_none() {
				return Err(invite_only(name));
			}
			return Ok(Entrance {
				room: key.clone(),
				durable: None,
				kind: Self::public_kind(room.policy),
				gate: Gate::Public,
			});
		}
		if let Some(id) = authority.managed_room_id_for_name(name) {
			let managed = authority
				.managed_room(id)
				.ok_or_else(|| Refusal::coded(FailureCode::NoSuchRoom, format!("no room named \"{name}\"")))?;
			if managed.policy.public_membership().is_none() {
				return Err(invite_only(name));
			}
			return Ok(Entrance {
				room: RoomKey::managed(id),
				durable: Some(id.into()),
				kind: Self::public_kind(managed.policy),
				gate: Gate::Managed {
					id: id.into(),
					generation: managed.generation,
				},
			});
		}
		if authority.room_link_active(name) && authority.managed_room(name).is_none() {
			return Ok(self.durable_entrance(name, MembershipKind::Participant, authority));
		}
		let waiting = RoomKey::public(name);
		if self.vacant.until(&waiting).is_some() {
			return Ok(Entrance {
				room: waiting,
				durable: Some(name.into()),
				kind: Self::public_kind(authority.recorded(name).1),
				gate: Gate::Public,
			});
		}
		Err(Refusal::coded(
			FailureCode::NoSuchRoom,
			format!("no room named \"{name}\""),
		))
	}

	/// Exact public admission follows a live publication or persisted authority
	/// generation. A dormant durable room is realized only at subscription.
	pub fn enter_publication(&self, id: &str, authority: &Authority) -> Result<Entrance, Refusal> {
		if let Some(room) = authority.publication_room(id) {
			if !room.managed {
				return Ok(self.durable_entrance(room.id, MembershipKind::Participant, authority));
			}
			return Ok(Entrance {
				room: RoomKey::managed(room.id),
				durable: Some(room.id.into()),
				kind: Self::public_kind(room.policy),
				gate: Gate::Managed {
					id: room.id.into(),
					generation: room.generation,
				},
			});
		}
		let key = self
			.by_entry
			.get(id)
			.ok_or_else(|| Refusal::coded(FailureCode::NoSuchRoom, "that room publication is no longer current"))?;
		let room = &self.rooms[key];
		if room.policy.public_membership().is_none() {
			return Err(Refusal::coded(
				FailureCode::NoSuchRoom,
				format!("room \"{}\" is invite-only; use an invitation or room link", room.name),
			));
		}
		Ok(Entrance {
			room: key.clone(),
			durable: None,
			kind: Self::public_kind(room.policy),
			gate: Gate::Public,
		})
	}

	/// The entrance a durable room link publishes: it rebuilds an empty room
	/// only when its first subscriber arrives.
	pub fn durable_entrance(&self, durable: &str, kind: MembershipKind, authority: &Authority) -> Entrance {
		Entrance {
			room: RoomKey::durable(durable),
			durable: Some(durable.into()),
			kind,
			gate: Gate::Link {
				name: durable.into(),
				generation: authority.room_link_generation(durable),
			},
		}
	}

	/// What a room reference says it is called, live or from its durable
	/// name. Empty when a private room came back from a link with nobody left
	/// to remember what it was called.
	pub fn called(&self, entrance: &Entrance, authority: &Authority) -> String {
		if let Some(room) = self.rooms.get(&entrance.room) {
			return room.name.clone();
		}
		(entrance.durable.as_deref()).map_or_else(String::new, |durable| authority.recorded(durable).0.into())
	}
	pub fn policy(&self, entrance: &Entrance, authority: &Authority) -> RoomPolicy {
		if let Some(room) = self.rooms.get(&entrance.room) {
			return room.policy;
		}
		(entrance.durable.as_deref()).map_or(RoomPolicy::Open, |durable| authority.recorded(durable).1)
	}
}
