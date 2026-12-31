//! Who is here, who just left, and how a room says so. Presence is the
//! room's own word: a membership is granted by subscribing and ends with the
//! connection or a leave, and everything below states that word to the
//! members and to the watchers following the live list.
use super::{Effects, MembershipKey, RoomKey, Rooms, notice::Notice, seating::Departure, state::folded};
use crate::{
	directory::{Event, RoomChange},
	room::authority::Kind,
	server::links::Authority,
};
use alloc::{string::String, sync::Arc, vec::Vec};

impl<C: Copy + Ord, R: Clone> Rooms<C, R> {
	/// Current seats only. Leaving or disconnecting immediately retires the introduction.
	pub fn room_members(
		&self,
		key: &RoomKey,
		seat: MembershipKey,
	) -> Result<impl Iterator<Item = crate::room::profile::Entry<&str>> + '_, super::Refusal> {
		let room = self
			.rooms
			.get(key)
			.filter(|room| room.member(seat).is_some())
			.ok_or_else(|| {
				super::Refusal::coded(
					crate::failure::FailureCode::NotRoomMember,
					"this room membership has ended",
				)
			})?;
		Ok(room.members.iter().filter_map(|member| {
			let profile = member.profile.as_deref();
			Some(crate::room::profile::Entry {
				name: member.nick.as_deref()?,
				member_kind: profile.map_or(crate::room::profile::MemberKind::Undeclared, |profile| profile.kind),
				about: profile.map_or("", |profile| profile.about()),
			})
		}))
	}

	/// A return clears the display-only name, including a changed spelling.
	pub(super) fn returning_name(&mut self, key: &RoomKey, nick: &str, effects: &mut Effects<C, R>) {
		let Some(room) = self.rooms.get_mut(key) else {
			return;
		};
		if let Some(old) = room.forget_offline(nick)
			&& old != nick
		{
			self.broadcast(key, effects, Notice::Forgotten(old), None);
		}
	}
	/// Arrivals hear the current online roster first, then bounded offline names.
	pub(super) fn offline_roster(&self, key: &RoomKey, connection: C, inbox: R, effects: &mut Effects<C, R>) {
		let room = &self.rooms[key];
		if !room.offline.is_empty() {
			effects.tell(
				connection,
				inbox,
				Notice::OfflineRoster(room.offline.iter().map(|name| name.nick.clone()).collect()),
			);
		}
	}
	/// Say `notice` to every member of `key`, skipping `except`.
	pub(super) fn broadcast(&self, key: &RoomKey, effects: &mut Effects<C, R>, notice: Notice, except: Option<C>) {
		let Some(room) = self.rooms.get(key) else {
			return;
		};
		for member in &room.members {
			if except == Some(member.connection) {
				continue;
			}
			effects.tell(member.connection, member.inbox.clone(), notice.clone());
		}
	}

	/// End one exact membership. `holder` is the connection whose other
	/// resources go with a replacement from a new connection.
	pub(super) fn leave_member(
		&mut self,
		key: &RoomKey,
		membership: MembershipKey,
		holder: Option<C>,
		how: Departure,
	) -> Effects<C, R> {
		let mut effects = Effects::default();
		let Some(room) = self.rooms.get_mut(key) else {
			return effects;
		};
		let Some(at) = room.members.iter().position(|member| member.key == membership) else {
			return effects;
		};
		let member = room.members.remove(at);
		room.authors.leave(member.author);
		let publications_changed = room.threads.release(member.author);
		effects.presence.push(member.connection);
		let (count, watching) = (room.members.len(), room.watching());
		let listed = room.policy.is_listed();
		// The bounded display copy survives the independently owned notice. An
		// empty room closes immediately and needs no retained offline name.
		let evicted = if how == Departure::Disconnected && count != 0 {
			member.nick.clone().and_then(|nick| room.remember_offline(nick))
		} else {
			None
		};
		// A same-connection resubscribe keeps the uploads and invitations its
		// continuing connection owns; every other ending cuts what the
		// membership let into the room.
		if how != Departure::Continued {
			#[expect(
				clippy::expect_used,
				reason = "this server's store minted the member's scope in `seating`"
			)]
			self.files
				.close_member(&member.files)
				.expect("a member's file scope belongs to this server's store");
			let minter = holder.unwrap_or(member.connection);
			self.retire_invitations_from(key, minter);
		}
		effects.release(member.connection, member.inbox);
		if publications_changed {
			self.broadcast(key, &mut effects, Notice::ThreadPublicationsChanged, None);
		}
		if matches!(how, Departure::Continued | Departure::Replaced) {
			// A continuing nickname receives no leave/join pair. Retire this
			// exact seat’s introduction before the replacement can publish.
			if let Some(nick) = member.nick.filter(|_| member.profile.is_some()) {
				self.broadcast(key, &mut effects, Notice::Profile { nick, profile: None }, None);
			}
			return effects;
		}
		let notice = match member.nick {
			None => Notice::Watching(watching),
			Some(nick) if how == Departure::Disconnected => Notice::Offline {
				names: Arc::from([nick]),
				count,
			},
			Some(nick) => Notice::Leave { nick, count },
		};
		if let Some(nick) = evicted {
			self.broadcast(key, &mut effects, Notice::Forgotten(nick), None);
		}
		self.broadcast(key, &mut effects, notice, None);
		// The record is drawn before the room is forgotten: a closed
		// event names the room by what it was.
		let entry = self.rooms[key].info();
		if count == 0 {
			effects.extend(self.forget_room(key));
			if listed {
				effects.events.push(Event::Room {
					kind: RoomChange::Closed,
					entry,
				});
			}
		} else if listed {
			effects.events.push(Event::Room {
				kind: RoomChange::Count,
				entry,
			});
		}
		effects
	}

	/// Retire every live invitation one connection minted into `key`.
	pub(super) fn retire_invitations_from(&mut self, key: &RoomKey, minter: C) {
		let Some(room) = self.rooms.get_mut(key) else {
			return;
		};
		let retired: Vec<_> = room
			.invitations
			.iter()
			.copied()
			.filter(|invitation| self.invitations.get(invitation).is_some_and(|row| row.minter == minter))
			.collect();
		for invitation in retired {
			room.invitations.remove(&invitation);
			self.invitations.remove(&invitation);
		}
	}

	/// Take a room out of the index: its invitations end, its lines stop
	/// answering, its files go, and its public name frees. Announcing the
	/// closure is the caller's. A private one waits for the seats it holds.
	pub(super) fn forget_room(&mut self, key: &RoomKey) -> Effects<C, R> {
		let mut effects = Effects::default();
		let Some(mut room) = self.rooms.remove(key) else {
			return effects;
		};
		if !room.policy.is_listed() {
			self.vacate(key, core::mem::take(&mut room.held));
		}
		if room.retain_numbering {
			self.numbering.room_dormant(key.clone(), room.line_numbers.start);
		}
		for invitation in &room.invitations {
			self.invitations.remove(invitation);
		}
		for line in &room.lines {
			self.retire_line(*line);
		}
		#[expect(
			clippy::expect_used,
			reason = "this server's store minted the room's scope in `entrance`"
		)]
		self.files
			.close_room(&room.files)
			.expect("a room's file scope belongs to this server's store");
		if room.policy.is_listed() {
			let public = folded(&room.name);
			if self.public.get(&public) == Some(key) {
				self.public.remove(&public);
			}
			self.by_entry.remove(room.entry_id.as_str());
		}
		let held = self.per_owner.get(&room.lifetime_owner).copied().unwrap_or(1);
		if held > 1 {
			self.per_owner.insert(room.lifetime_owner, held - 1);
		} else {
			self.per_owner.remove(&room.lifetime_owner);
		}
		for member in room.members {
			effects.presence.push(member.connection);
			effects.release(member.connection, member.inbox);
		}
		self.uploads.retain(|_, upload| &upload.room != key);
		effects
	}

	/// A line stops answering its holders: its row goes, and the history
	/// row it named, if any, is no longer editable from here.
	pub(super) fn retire_line(&mut self, key: super::LineKey) {
		let Some(line) = self.lines.remove(&key) else {
			return;
		};
		if let Some(token) = line.kept {
			self.kept_lines.remove(&token);
		}
		if let (Some(author), Some(operation)) = (line.shown.author, line.named.as_deref())
			&& let Some(names) = self.named.get_mut(&author)
		{
			names.remove(operation);
			if names.is_empty() {
				self.named.remove(&author);
			}
		}
		if let Some(room) = self.rooms.get_mut(&line.room) {
			room.lines.remove(&key);
		}
	}

	/// The connection ended: every membership it held goes as a leave would
	/// with its seat held, every room it opened and never entered goes with
	/// it, and every upload and invitation it owned ends.
	pub fn connection_closed(&mut self, connection: C, now: u64) -> Effects<C, R> {
		let mut effects = Effects::default();
		let keys: Vec<RoomKey> = self.rooms.keys().cloned().collect();
		for key in keys {
			let membership = self.rooms[&key].member_of(connection).map(|member| member.key);
			match membership {
				Some(membership) => {
					effects.extend(self.drop_seat(&key, membership, now));
				}
				None => {
					let room = &self.rooms[&key];
					if room.members.is_empty() && room.lifetime_owner == connection {
						effects.extend(self.forget_room(&key));
					}
				}
			}
		}
		self.uploads.retain(|_, upload| upload.uploader != connection);
		effects
	}

	/// One seat ends as its connection would end it: the room says its member
	/// is offline, and holds the seat for them.
	pub(super) fn drop_seat(&mut self, key: &RoomKey, membership: MembershipKey, now: u64) -> Effects<C, R> {
		self.hold_seat(key, membership, now);
		self.leave_member(key, membership, None, Departure::Disconnected)
	}

	/// A member is asked to leave by a steward: everyone hears why first, the
	/// member hears the room's word, and the leave follows.
	pub fn kick(&mut self, key: &RoomKey, nick: &str, now: u64) -> Result<Effects<C, R>, super::Refusal> {
		if nick.is_empty() {
			return Err(super::Refusal::plain("kick names the member to ask out"));
		}
		let room = self
			.rooms
			.get(key)
			.ok_or_else(|| super::Refusal::plain("that room is not occupied"))?;
		let (member, nick) = room
			.member_named(nick)
			.and_then(|member| Some((member, member.nick.clone()?)))
			.ok_or_else(|| super::Refusal::plain(alloc::format!("nobody here answers to \"{nick}\"")))?;
		let (membership, connection, inbox, name) =
			(member.key, member.connection, member.inbox.clone(), room.name.clone());
		let mut effects = Effects::default();
		self.broadcast(
			key,
			&mut effects,
			Notice::Said(alloc::format!("{nick} was asked to leave")),
			None,
		);
		effects.tell(
			connection,
			inbox,
			Notice::Ended(alloc::format!("You were asked to leave #{name}.")),
		);
		self.hold_seat(key, membership, now);
		effects.extend(self.leave_member(key, membership, None, Departure::Ended));
		Ok(effects)
	}

	/// A room authority rotated: every member of the room named hears which
	/// generation ended.
	pub fn authority_changed(&self, name: &str, kind: Kind, token: &str) -> Effects<C, R> {
		let mut effects = Effects::default();
		let wanted = name.to_lowercase();
		for room in self.rooms.values() {
			if room.durable_name().to_lowercase() != wanted {
				continue;
			}
			for member in &room.members {
				effects.tell(
					member.connection,
					member.inbox.clone(),
					Notice::AuthorityChanged {
						kind,
						token: token.into(),
					},
				);
			}
		}
		effects
	}

	/// A managed room's public name or policy changed in the authority. The
	/// live room, if any, follows: its listing moves, its members are told,
	/// and the watchers hear the room close or open under its name.
	pub fn policy_changed(&mut self, id: &str, authority: &Authority) -> Result<Effects<C, R>, super::Refusal> {
		let mut effects = Effects::default();
		let Some(managed) = authority.managed_room(id) else {
			return Ok(effects);
		};
		let key = RoomKey::managed(id);
		let Some(room) = self.rooms.get(&key) else {
			return Ok(effects);
		};
		let (old_name, was_listed, old_entry) = (room.name.clone(), room.policy.is_listed(), room.info());
		let listed = managed.policy.is_listed();
		if listed && managed.name.to_lowercase() != old_name.to_lowercase() && self.public_name_taken(&managed.name) {
			return Err(super::Refusal::coded(
				crate::failure::FailureCode::RoomExists,
				alloc::format!("room \"{}\" already exists", managed.name),
			));
		}
		if was_listed {
			let public = folded(&old_name);
			if self.public.get(&public) == Some(&key) {
				self.public.remove(&public);
			}
		}
		let Some(room) = self.rooms.get_mut(&key) else {
			return Err(super::Refusal::coded(
				crate::failure::FailureCode::NoSuchRoom,
				alloc::format!("no room named \"{old_name}\""),
			));
		};
		room.name = managed.name.clone();
		room.policy = managed.policy;
		let entry_id = String::from(room.entry_id.as_str());
		if listed {
			self.public.insert(folded(&managed.name), key.clone());
			self.by_entry.insert(entry_id, key.clone());
		} else {
			self.by_entry.remove(&entry_id);
		}
		self.broadcast(&key, &mut effects, Notice::PolicyChanged(managed.policy), None);
		let renamed = old_name.to_lowercase() != managed.name.to_lowercase();
		if was_listed && (!listed || renamed) {
			effects.events.push(Event::Room {
				kind: RoomChange::Closed,
				entry: crate::directory::RoomInfo {
					count: crate::fields::Nullable::Value(crate::fields::SafeInteger::ZERO),
					..old_entry
				},
			});
		}
		if listed && !self.rooms[&key].members.is_empty() {
			effects.events.push(Event::Room {
				kind: if was_listed && !renamed {
					RoomChange::Count
				} else {
					RoomChange::Opened
				},
				entry: self.rooms[&key].info(),
			});
		}
		Ok(effects)
	}
}
