//! Seating a member through an entrance: the gate is checked again, the
//! nickname is claimed, and the membership's facets are handed out.
use super::{
	Effects, MembershipKey, Refusal, Refused, RoomKey, Rooms,
	entrance::{Entrance, Fresh, Gate, closed},
	notice::Notice,
	state::{Member, Room},
};
use crate::{
	directory::{Event, RoomChange, creation::RecoveryKey},
	failure::FailureCode,
	room::{
		carries::Carries,
		inbox::nick_refusal,
		join_token::JoinToken,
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
	/// Seat `connection` in the room `entrance` names, under `join`, the token
	/// this join carried. `seat` and `subject_facet` are the adapter's freshly
	/// minted capabilities for this membership. A refusal
	/// gives them back with the inbox. `claimant` names the durable identity
	/// a connection proved, if it proved one: two connections that proved the
	/// same one are one peer.
	#[allow(clippy::too_many_arguments)]
	pub fn subscribe<'a>(
		&mut self,
		connection: C,
		entrance: &Entrance,
		nick: &str,
		join: JoinToken,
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
		// A spent invitation refuses before anything else, because nothing else
		// the person changes can help. Its one admission is still taken in
		// `seat`, in this turn, last of everything that can refuse.
		if !self.gate_open(connection, entrance, authority) {
			return Err(refuse(match entrance.gate {
				Gate::Invitation(_) => Refusal::coded(FailureCode::InvitationEnded, "this room invitation has ended"),
				Gate::Link { .. } => Refusal::coded(FailureCode::NoSuchRoom, "this room link was revoked"),
				_ => Refusal::coded(FailureCode::NoSuchRoom, "this room entrance is no longer offered"),
			}));
		}
		if let Some(invalid) = nick_refusal(nick) {
			return Err(refuse(invalid.into()));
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
			join,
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

	/// Room `key`, which `seat` found before taking the admission. Nothing in
	/// that turn closes it. `leave_member` forgets a room only after a member
	/// left, ended, or disconnected, and `seat` retires a seat only as
	/// continued or replaced, which returns before that step.
	fn found_room(&mut self, key: &RoomKey) -> &mut Room<C, R> {
		#[expect(
			clippy::expect_used,
			reason = "seat finds the room first, and a continued or replaced seat never forgets it"
		)]
		self.rooms
			.get_mut(key)
			.expect("a room seat found stays open for its turn")
	}

	#[allow(clippy::too_many_arguments)]
	fn seat<'a>(
		&mut self,
		connection: C,
		entrance: &Entrance,
		nick: &str,
		join: JoinToken,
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
		// A voucher is spent only where a holder stands in the way, and once.
		let mut entitlement: Option<bool> = None;
		let mut entitled = |directory: &mut Directory<C, R>| -> bool {
			*entitlement.get_or_insert_with(|| voucher.is_some_and(|voucher| directory.redeem_voucher(nick, &voucher)))
		};
		let previous = room.member_named(nick);
		let previous_author = previous
			.filter(|member| member.nick == nick)
			.map(|member| member.author);
		let previous_spelling = previous
			.filter(|member| member.nick != nick)
			.map(|member| member.nick.clone());
		let previous = previous.map(|member| (member.key, member.connection));
		if let Some((_, holder)) = previous
			&& holder != connection
			&& !same_claimant(holder, connection)
			&& !entitled(directory)
		{
			return Err(refuse(Refusal::coded(
				FailureCode::NickTaken,
				format!("name \"{nick}\" is already claimed"),
			)));
		}
		// The room is not the only holder of a name: someone who left this
		// room but stayed connected still answers to theirs for direct
		// messages, so granting it here would put one name on two people.
		if directory.registered_by_another(connection, nick, same_claimant) && !entitled(directory) {
			return Err(refuse(Refusal::coded(
				FailureCode::NickTaken,
				format!("name \"{nick}\" is held for direct messages by a member who is still connected"),
			)));
		}
		let already = room
			.member_of(connection)
			.map(|member| (member.key, member.nick.clone()));
		let count_before = room.members.len();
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
		if let Gate::Invitation(key) = &entrance.gate {
			// The gate is checked and its one admission taken in one step, last
			// of everything that can refuse. Nothing after it refuses.
			let admitted = self
				.invitations
				.get_mut(key)
				.is_some_and(|row| row.admission.admit().is_ok());
			if !admitted {
				return Err(refuse(Refusal::coded(
					FailureCode::InvitationEnded,
					"this room invitation has ended",
				)));
			}
		}
		let mut effects = Effects::default();
		let key = MembershipKey(self.next_id());
		let room = self.found_room(&entrance.room);
		let proved = claimant(connection).map(|designator| authority.proved_peer(designator));
		let author = crate::room::author::Author::seated(room.entry_id.as_str(), proved, nick, key.0);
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
		let room = self.found_room(&entrance.room);
		room.members.push(Member {
			key,
			author,
			nick: nick.into(),
			inbox: inbox.clone(),
			connection,
			join,
			kind: entrance.kind,
			away: String::new(),
			profile: None,
			typing_until: core::cell::Cell::new(0),
			files,
		});
		effects.presence.push(connection);
		let count = room.members.len();
		let listed = room.policy.is_listed();
		// Complete room metadata precedes the occupancy that marks arrival.
		// Visibility alone cannot distinguish open and moderated rooms.
		effects.tell(connection, inbox.clone(), Notice::Carries(Carries::EVERYTHING));
		effects.tell(connection, inbox.clone(), Notice::PolicyChanged(room.policy));
		effects.tell(connection, inbox.clone(), Notice::Listed(listed));
		self.returning_name(&entrance.room, nick, &mut effects);
		if let Some((_, old_nick)) = already.filter(|(_, old)| !crate::room::inbox::same_nick(old, nick)) {
			self.broadcast(
				&entrance.room,
				&mut effects,
				Notice::Leave { nick: old_nick, count },
				None,
			);
		}
		let announce = previous.is_none() || previous_spelling.is_some();
		if let Some(spelling) = previous_spelling {
			// Roster keys preserve display spelling. A replacement can publish
			// its own profile only after readers know its current key.
			self.broadcast(&entrance.room, &mut effects, Notice::Forgotten(spelling), None);
		}
		if announce {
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
		for member in room
			.members
			.iter()
			.filter(|member| !member.away.is_empty() && member.key != key)
		{
			effects.tell(
				connection,
				inbox.clone(),
				Notice::Away {
					nick: member.nick.clone(),
					why: member.away.clone(),
				},
			);
		}
		let mut profiles = room
			.members
			.iter()
			.filter_map(|m| m.profile.as_ref().map(|p| (&m.nick, p)))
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
