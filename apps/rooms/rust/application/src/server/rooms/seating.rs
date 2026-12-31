//! Seating a member through an entrance: the gate is checked again, the
//! nickname is claimed, and the membership's facets are handed out.
use super::{
	Effects, MembershipKey, Refusal, Refused, Rooms,
	entrance::{Entrance, Fresh, Gate, closed},
	notice::Notice,
	state::Member,
};
use crate::{
	directory::{Event, RoomChange, creation::RecoveryKey},
	failure::FailureCode,
	room::{
		carries::Carries,
		inbox::requested_nick,
		policy::{MembershipKind, RoomPolicy},
	},
	server::{directory::Directory, links::Authority},
};
use alloc::{format, string::String};

/// A seated member and what seating them asked for.
#[derive(Debug, PartialEq)]
pub struct Subscribed<C, R> {
	pub membership: MembershipKey,
	pub kind: MembershipKind,
	pub effects: Effects<C, R>,
}

impl<C: Copy + Ord, R: Clone> Rooms<C, R> {
	/// Seat `connection` in the room `entrance` names. `seat` and `subject_facet` are
	/// the adapter's freshly minted tokens for this membership. A refusal
	/// gives them back with the inbox. An empty `nick` seats a reader the room
	/// counts and does not name. `claimant` names the durable identity
	/// a connection proved, if it proved one: two connections that proved the
	/// same one are one peer.
	#[allow(clippy::too_many_arguments)]
	pub fn subscribe<'a>(
		&mut self,
		connection: C,
		entrance: &Entrance,
		nick: &str,
		inbox: R,
		voucher: Option<[u8; super::super::directory::NAME_VOUCHER_BYTES]>,
		seat: R,
		subject_facet: Option<R>,
		directory: &mut Directory<C, R>,
		claimant: impl Fn(C) -> Option<&'a str>,
		authority: &Authority,
		fresh: Option<Fresh>,
	) -> Result<Subscribed<C, R>, Refused<R>> {
		let mut returned = alloc::vec![inbox.clone(), seat.clone()];
		returned.extend(subject_facet.clone());
		let refuse = |refusal: Refusal| Refused { refusal, returned };
		if !self.gate_open(connection, entrance, authority) {
			return Err(refuse(match entrance.gate {
				Gate::Link { .. } => Refusal::coded(FailureCode::NoSuchRoom, "this room link was revoked"),
				Gate::Invitation(_) => Refusal::coded(FailureCode::InvitationEnded, "this room invitation has ended"),
				_ => Refusal::coded(FailureCode::NoSuchRoom, "this room entrance is no longer offered"),
			}));
		}
		let nick = match requested_nick(nick) {
			Ok(nick) => nick,
			Err(invalid) => return Err(refuse(invalid.into())),
		};
		if let Err(refusal) = self.not_being_forgotten(&entrance.room) {
			return Err(refuse(refusal));
		}
		let created = if !self.rooms.contains_key(&entrance.room) {
			let Some(durable) = entrance.durable.as_deref() else {
				return Err(refuse(Refusal::coded(
					FailureCode::NoSuchRoom,
					"this room entrance is no longer offered",
				)));
			};
			let Some(fresh) = fresh else {
				return Err(refuse(Refusal::plain("a durable room needs a fresh identity")));
			};
			let managed = authority.managed_room(durable);
			let opaque = RecoveryKey::accepts(durable);
			let (name, policy) = match managed {
				Some(managed) => (managed.name.clone(), managed.policy),
				None if opaque => (String::new(), RoomPolicy::Private),
				None => (durable.into(), RoomPolicy::Open),
			};
			let subject = authority.subject(durable).cloned().unwrap_or_default();
			let room = match self.make_room(
				&name,
				entrance.room.clone(),
				policy,
				connection,
				fresh.entry_id,
				subject,
				authority,
			) {
				Ok(room) => room,
				Err(refusal) => return Err(refuse(refusal)),
			};
			if let Err(refusal) = self.register_room(room) {
				return Err(refuse(refusal));
			}
			true
		} else {
			false
		};
		match self.seat(
			connection,
			entrance,
			nick,
			inbox,
			voucher,
			seat,
			subject_facet,
			directory,
			claimant,
			authority,
		) {
			Ok(subscribed) => Ok(subscribed),
			Err(refused) => {
				if created {
					self.forget_room(&entrance.room);
				}
				Err(refused)
			}
		}
	}

	#[allow(clippy::too_many_arguments)]
	fn seat<'a>(
		&mut self,
		connection: C,
		entrance: &Entrance,
		nick: Option<&str>,
		inbox: R,
		voucher: Option<[u8; super::super::directory::NAME_VOUCHER_BYTES]>,
		seat: R,
		subject_facet: Option<R>,
		directory: &mut Directory<C, R>,
		claimant: impl Fn(C) -> Option<&'a str>,
		authority: &Authority,
	) -> Result<Subscribed<C, R>, Refused<R>> {
		let mut returned = alloc::vec![inbox.clone(), seat.clone()];
		returned.extend(subject_facet.clone());
		let refuse = |refusal: Refusal| Refused { refusal, returned };
		let Some(room) = self.rooms.get(&entrance.room) else {
			return Err(refuse(closed()));
		};
		let same_claimant = |a: C, b: C| a == b || claimant(a).is_some_and(|proved| claimant(b) == Some(proved));
		let previous = nick.and_then(|nick| room.member_named(nick));
		let previous_author = previous
			.filter(|member| member.nick.as_deref() == nick)
			.map(|member| member.author);
		let previous_spelling = previous
			.filter(|member| member.nick.as_deref() != nick)
			.and_then(|member| member.nick.clone());
		let previous = previous.map(|member| (member.key, member.connection));
		// The voucher that lets this claim past another holder of the name.
		let mut spends = None;
		if let Some(nick) = nick {
			let honored = voucher.filter(|voucher| directory.honors_voucher(nick, voucher));
			let taken = previous.is_some_and(|(_, holder)| !same_claimant(holder, connection));
			if taken && honored.is_none() {
				return Err(refuse(Refusal::coded(
					FailureCode::NickTaken,
					format!("name \"{nick}\" is already claimed"),
				)));
			}
			// The room is not the only holder of a name: someone who left this
			// room but stayed connected still answers to theirs for direct
			// messages, so granting it here would put one name on two people.
			let registered = directory.registered_by_another(connection, nick, same_claimant);
			if registered && honored.is_none() {
				return Err(refuse(Refusal::coded(
					FailureCode::NickTaken,
					format!("name \"{nick}\" is held for direct messages by a member who is still connected"),
				)));
			}
			spends = honored.filter(|_| taken || registered).map(|voucher| (nick, voucher));
		}
		let already = room
			.member_of(connection)
			.map(|member| (member.key, member.nick.clone()));
		let (count_before, watching_before) = (room.members.len(), room.watching());
		let replacing = previous.filter(|(_, holder)| *holder != connection).map(|(key, _)| key);
		let Some(names) = room.roster_for(connection, nick, replacing) else {
			return Err(refuse(Refusal::coded(
				FailureCode::RoomFull,
				format!(
					"a room may hold at most {} live members, each named within one line",
					super::MAX_ROOM_MEMBERS
				),
			)));
		};
		// Everything that can refuse is taken before an old seat leaves, so a
		// refusal changes nothing. Leaving ends what the old seat let in, which
		// can be the very invitation admitting this claim.
		let files = match self.files.member(&room.files) {
			Ok(files) => files,
			Err(error) => return Err(refuse(Refusal::plain(error))),
		};
		if let Some((nick, voucher)) = spends {
			directory.redeem_voucher(nick, &voucher);
		}
		let admitted = match &entrance.gate {
			Gate::Invitation(key) => Some(*key),
			_ => None,
		};
		// The seat this invitation admitted is joining again, which happens
		// when the answer to its first join never arrived. That is the same
		// admission, so nothing more is taken.
		let returning = admitted.is_some()
			&& room
				.member_of(connection)
				.is_some_and(|member| member.admitted == admitted);
		if let Some(key) = admitted.filter(|_| !returning) {
			// The gate check above found this invitation open in this turn, and
			// nothing since ends it, so its one admission is taken here.
			let taken = self.invitations.get_mut(&key).map(|row| row.admission.admit());
			debug_assert!(matches!(taken, Some(Ok(()))), "an open invitation admits");
		}
		let mut effects = Effects::default();
		let key = MembershipKey(self.next_id());
		let Some(room) = self.rooms.get_mut(&entrance.room) else {
			return Err(refuse(closed()));
		};
		let proved = claimant(connection).map(|designator| authority.proved_peer(designator));
		let author =
			crate::room::author::Author::seated(room.entry_id.as_str(), proved, nick.unwrap_or_default(), key.0);
		// Count the admitted seat before retiring a seat it replaces. The same
		// proved author therefore never crosses zero during this transaction.
		room.authors.seat(author);
		// A proved reconnect may arrive before the replaced transport's terminal
		// edge. Its claim distinguishes a replacement from a collision, so the
		// old connection's seat goes rather than transferring with the name.
		if let Some((key, holder)) = previous.filter(|(_, holder)| *holder != connection) {
			effects.extend(self.leave_member(&entrance.room, key, Some(holder), Departure::Replaced));
		}
		if let Some((key, _)) = already {
			effects.extend(self.leave_member(&entrance.room, key, None, Departure::Continued));
		}
		self.occupy(&entrance.room);
		let Some(room) = self.rooms.get_mut(&entrance.room) else {
			return Err(refuse(closed()));
		};
		// A connection that stepped out to come back under another name is not
		// also away under the old one.
		let renamed = room
			.held
			.take_back(connection, nick)
			.and_then(|old| room.forget_offline(&old));
		room.members.push(Member {
			key,
			author,
			nick: nick.map(String::from),
			inbox: inbox.clone(),
			connection,
			kind: entrance.kind,
			admitted,
			away: String::new(),
			profile: None,
			typing_until: core::cell::Cell::new(0),
			files,
		});
		effects.presence.push(connection);
		let (count, watching) = (room.members.len(), room.watching());
		let listed = room.policy.is_listed();
		// Complete room metadata precedes the occupancy that marks arrival.
		// Visibility alone cannot distinguish open and moderated rooms.
		effects.tell(connection, inbox.clone(), Notice::Carries(Carries::EVERYTHING));
		effects.tell(connection, inbox.clone(), Notice::PolicyChanged(room.policy));
		effects.tell(connection, inbox.clone(), Notice::Listed(listed));
		if watching == watching_before {
			effects.tell(connection, inbox.clone(), Notice::Watching(watching));
		} else {
			self.broadcast(&entrance.room, &mut effects, Notice::Watching(watching), None);
		}
		if let Some(old) = renamed {
			self.broadcast(&entrance.room, &mut effects, Notice::Forgotten(old), None);
		}
		if let Some(nick) = nick {
			self.returning_name(&entrance.room, nick, &mut effects);
		}
		let left = already
			.and_then(|(_, old)| old)
			.filter(|old| !nick.is_some_and(|nick| crate::room::inbox::same_nick(old, nick)));
		if let Some(old_nick) = left {
			self.broadcast(
				&entrance.room,
				&mut effects,
				Notice::Leave { nick: old_nick, count },
				None,
			);
		}
		let arrived = nick.filter(|_| previous.is_none() || previous_spelling.is_some());
		if let Some(spelling) = previous_spelling {
			// Roster keys preserve display spelling. A replacement can publish
			// its own profile only after readers know its current key.
			self.broadcast(&entrance.room, &mut effects, Notice::Forgotten(spelling), None);
		}
		if let Some(nick) = arrived {
			self.broadcast(
				&entrance.room,
				&mut effects,
				Notice::Join {
					nick: nick.into(),
					count,
				},
				None,
			);
		} else if previous_author.is_some_and(|previous| previous != author) {
			self.broadcast(
				&entrance.room,
				&mut effects,
				Notice::AuthorPresenceChanged,
				Some(connection),
			);
		}
		if count != count_before && listed {
			let room = &self.rooms[&entrance.room];
			effects.events.push(Event::Room {
				kind: if count_before == 0 {
					RoomChange::Opened
				} else {
					RoomChange::Count
				},
				entry: room.info(),
			});
		}
		let room = &self.rooms[&entrance.room];
		effects.tell(connection, inbox.clone(), Notice::Roster(names));
		self.offline_roster(&entrance.room, connection, inbox.clone(), &mut effects);
		for (nick, member) in room
			.members
			.iter()
			.filter(|member| !member.away.is_empty() && member.key != key)
			.filter_map(|member| Some((member.nick.as_ref()?, member)))
		{
			effects.tell(
				connection,
				inbox.clone(),
				Notice::Away {
					nick: nick.clone(),
					why: member.away.clone(),
				},
			);
		}
		let mut profiles = room
			.members
			.iter()
			.filter_map(|m| m.nick.as_ref().zip(m.profile.as_ref()))
			.peekable();
		while let Some((name, first)) = profiles.next() {
			let notice = if profiles.peek().is_none() {
				Notice::Profile {
					nick: name.clone(),
					profile: Some(first.clone()),
				}
			} else {
				let entries = core::iter::once((name, first))
					.chain(profiles.by_ref().take(crate::room::profile::MAX_BATCH - 1))
					.map(|(n, p)| (n.clone(), p.clone()))
					.collect::<alloc::vec::Vec<_>>();
				Notice::Profiles(entries)
			};
			effects.tell(connection, inbox.clone(), notice);
		}
		if !room.subject.is_empty() {
			effects.tell(
				connection,
				inbox,
				Notice::Subject {
					subject: room.subject.clone(),
					changed: false,
				},
			);
		}
		Ok(Subscribed {
			membership: key,
			kind: entrance.kind,
			effects,
		})
	}
}

/// How a membership ends, which decides what is said and what goes with it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Departure {
	/// A real leave: announced, and the room closes if it emptied.
	Left,
	/// The connection ended. Authority is released. A display name stays offline.
	Disconnected,
	/// A departure with the room's word said first to the member.
	Ended,
	/// The same connection continuing one membership under a new seat.
	Continued,
	/// Another connection of the same peer took the name. The replaced seat goes
	/// quietly with everything its connection held.
	Replaced,
}
