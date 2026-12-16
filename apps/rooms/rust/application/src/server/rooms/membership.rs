//! What one live seat may ask of its room. The capability identifies the
//! membership. No nickname or calling connection authorizes an act, and an
//! observer seat may watch but not speak.
use super::{
	Effects, HISTORY_ANSWERED, InvitationKey, LineKey, MAX_AWAY, MAX_ROOM_INVITATIONS, MembershipKey, Refusal, RoomKey,
	Rooms, UploadKey,
	entrance::{Entrance, Gate},
	notice::Notice,
	seating::Departure,
	state::{Invitation, Line, Upload},
};
use crate::{
	failure::FailureCode,
	files::FileDescription,
	room::{
		carries::Carried,
		line::{MAX_LINE_BYTES, Posted},
		membership::{TYPING_CLEAR_MS, TYPING_REPEAT_MS},
		message::{ChangeKind, LineId},
		place::{Place, ThreadWord},
		policy::MembershipKind,
		threads,
	},
	server::history::{self, KeptLine, LINES_KEPT},
};
use alloc::{format, string::String, sync::Arc, vec::Vec};

type Members<C, R> = alloc::collections::BTreeMap<RoomKey, super::state::Room<C, R>>;

fn ended() -> Refusal {
	Refusal::coded(FailureCode::NotRoomMember, "this room membership has ended")
}
/// The live room a seat verb mutates. A missing room means the seat has ended.
fn live<'a, C, R>(rooms: &'a mut Members<C, R>, room: &RoomKey) -> Result<&'a mut super::state::Room<C, R>, Refusal> {
	rooms.get_mut(room).ok_or_else(ended)
}

/// The seat a verb acts for, borrowing the rooms alone so the store and the
/// counters beside them stay free to change.
fn seated<'a, C: Copy + PartialEq, R>(
	rooms: &'a Members<C, R>,
	room: &RoomKey,
	membership: MembershipKey,
) -> Result<&'a super::state::Member<C, R>, Refusal> {
	rooms
		.get(room)
		.and_then(|room| room.member(membership))
		.ok_or_else(ended)
}
fn participant<'a, C: Copy + PartialEq, R>(
	rooms: &'a Members<C, R>,
	room: &RoomKey,
	membership: MembershipKey,
) -> Result<&'a super::state::Member<C, R>, Refusal> {
	let member = seated(rooms, room, membership)?;
	if member.kind != MembershipKind::Participant {
		return Err(Refusal::coded(
			FailureCode::ReadOnlyMembership,
			"this observer membership cannot speak in the room",
		));
	}
	Ok(member)
}

impl<C: Copy + Ord, R: Clone> Rooms<C, R> {
	/// Cheap authority admission before adapters spend an operation budget or
	/// mint actors. Capability possession still selects the exact membership.
	pub fn require_participant(&self, room: &RoomKey, membership: MembershipKey) -> Result<(), Refusal> {
		participant(&self.rooms, room, membership).map(|_| ())
	}
	pub fn membership_kind(&self, room: &RoomKey, membership: MembershipKey) -> Result<MembershipKind, Refusal> {
		Ok(seated(&self.rooms, room, membership)?.kind)
	}

	/// The comparison identity answers only through the live seat.
	pub fn membership_author(
		&self,
		room: &RoomKey,
		membership: MembershipKey,
	) -> Result<crate::room::author::Author, Refusal> {
		Ok(seated(&self.rooms, room, membership)?.author)
	}

	fn next_line(&mut self, room: &RoomKey) -> Result<LineId, Refusal> {
		let held = live(&mut self.rooms, room)?;
		held.line_numbers
			.next()
			.and_then(LineId::new)
			.ok_or_else(|| Refusal::plain("this room has said all it can"))
	}

	/// Whether the room takes a line where its poster put it, before anything
	/// of the line commits. An act goes in a thread and nowhere else, and a
	/// line joins only a thread that is open.
	fn admit_place(&self, room: &RoomKey, carried: &Carried) -> Result<(), Refusal> {
		if carried.act.is_some() && !matches!(carried.place, Place::In(_)) {
			return Err(Refusal::coded(
				FailureCode::ActRefused,
				"an act goes in a thread, never in the main stream",
			));
		}
		let held = self.rooms.get(room).ok_or_else(ended)?;
		held.threads.admit(carried.place).map_err(|threads::NotOpen| {
			Refusal::coded(FailureCode::ThreadNotOpen, "that thread is not open in this room")
		})
	}

	/// Say one line. The adapter's line actor is named by the answered key.
	pub fn post(
		&mut self,
		room: &RoomKey,
		membership: MembershipKey,
		text: &str,
		now: u64,
	) -> Result<(LineKey, super::Mutation<C, R>), Refusal> {
		self.post_delivered(room, membership, text, Carried::default(), now, None)
	}

	#[allow(clippy::too_many_arguments)]
	pub fn post_delivered(
		&mut self,
		room: &RoomKey,
		membership: MembershipKey,
		text: &str,
		carried: Carried,
		now: u64,
		delivery: Option<super::Delivery<C>>,
	) -> Result<(LineKey, super::Mutation<C, R>), Refusal> {
		let member = participant(&self.rooms, room, membership)?;
		if text.len() > MAX_LINE_BYTES {
			return Err(Refusal::plain(format!("a line may be at most {MAX_LINE_BYTES} bytes")));
		}
		self.admit_place(room, &carried)?;
		let nick = member.nick.clone();
		let receipt = delivery
			.filter(|d| d.caller == member.connection)
			.map(|d| super::receipts::Retained {
				membership,
				request: d.request,
				normalized: false,
			});
		self.said(room, membership, nick, text, carried, now, Vec::new(), receipt)
	}

	/// Publish every file staged by this membership as one line. Wall time
	/// dates the history entry. Monotonic time governs upload lifetimes.
	pub fn post_files(
		&mut self,
		room: &RoomKey,
		membership: MembershipKey,
		caption: &str,
		wall_ms: u64,
		monotonic_ms: u64,
	) -> Result<(LineKey, super::Mutation<C, R>), Refusal> {
		self.post_files_delivered(
			room,
			membership,
			caption,
			Carried::default(),
			wall_ms,
			monotonic_ms,
			None,
		)
	}

	#[allow(clippy::too_many_arguments)]
	pub fn post_files_delivered(
		&mut self,
		room: &RoomKey,
		membership: MembershipKey,
		caption: &str,
		mut carried: Carried,
		wall_ms: u64,
		monotonic_ms: u64,
		delivery: Option<super::Delivery<C>>,
	) -> Result<(LineKey, super::Mutation<C, R>), Refusal> {
		self.file_time(monotonic_ms)?;
		let member = participant(&self.rooms, room, membership)?;
		self.admit_place(room, &carried)?;
		if caption.len() > MAX_LINE_BYTES {
			return Err(Refusal::plain(format!(
				"a caption may be at most {MAX_LINE_BYTES} bytes"
			)));
		}
		let nick = member.nick.clone();
		let receipt = delivery
			.filter(|d| d.caller == member.connection)
			.map(|d| super::receipts::Retained {
				membership,
				request: d.request,
				normalized: caption.is_empty(),
			});
		if self.rooms[room].line_numbers.is_empty() {
			return Err(Refusal::plain("this room has said all it can"));
		}
		let files = self.files.post(&member.files).map_err(Refusal::plain)?;
		if files.is_empty() {
			return Err(Refusal::coded(FailureCode::UploadIncomplete, "no files are staged"));
		}
		let caption: String = if caption.is_empty() {
			files
				.first()
				.map(|file| file.description().name().into())
				.unwrap_or_default()
		} else {
			caption.into()
		};
		carried.previews = carried.previews.retained_for(&caption);
		self.said(room, membership, nick, &caption, carried, wall_ms, files, receipt)
	}

	#[allow(clippy::too_many_arguments)]
	fn said(
		&mut self,
		room: &RoomKey,
		membership: MembershipKey,
		nick: String,
		text: &str,
		carried: Carried,
		now: u64,
		mut files: Vec<crate::files::HostedFile>,
		receipt: Option<super::receipts::Retained>,
	) -> Result<(LineKey, super::Mutation<C, R>), Refusal> {
		let author = seated(&self.rooms, room, membership)?.author;
		let id = self.next_line(room)?;
		let blobs: Vec<_> = files.iter().map(|file| file.blob()).collect();
		let line = {
			let held = &self.rooms[room];
			self.files
				.line(
					&held.files,
					id,
					nick.clone(),
					&mut files,
					Posted::of(!carried.links.is_empty(), text),
				)
				.map_err(Refusal::plain)?
		};
		// The line's one body: the history row, the editable row, and every
		// member's notice share it, so a room of members costs one copy.
		let (place, act) = (carried.place, carried.act);
		let shown = Arc::new(KeptLine {
			author: Some(author),
			id,
			from: nick,
			text: text.into(),
			previews: carried.previews,
			links: carried.links,
			place,
			act,
			at: now,
		});
		let mut effects = Effects::default();
		let mut mutation = super::Mutation::default();
		let kept = match self.history.as_mut() {
			Some(history) => {
				let recorded = history
					.record(room.as_str(), shown.clone(), &self.rooms[room].threads)
					.map_err(Refusal::plain)?;
				// The editable window is the history the room keeps: a row
				// leaving the index takes its line with it, and a room
				// evicted whole takes every line it still answered.
				if let Some(retired) = recorded.retired
					&& let Some(line) = self.kept_lines.get(&retired).copied()
				{
					self.retire_line(line);
				}
				if let history::Persist::Append { evicted, .. } = &recorded.persist {
					for evicted in evicted {
						let lines: Vec<LineKey> = self
							.rooms
							.get(&RoomKey::from_text(evicted))
							.map(|room| room.lines.iter().copied().collect())
							.unwrap_or_default();
						for line in lines {
							self.retire_line(line);
						}
					}
				}
				mutation.persist = Some(recorded.persist);
				Some(recorded.token)
			}
			None => {
				// Without history the window closes on its own count, oldest
				// first, at the size a kept room's would.
				let oldest = self.rooms[room]
					.lines
					.first()
					.copied()
					.filter(|_| self.rooms[room].lines.len() >= LINES_KEPT);
				if let Some(oldest) = oldest {
					self.retire_line(oldest);
				}
				None
			}
		};
		let key = LineKey(self.next_id());
		let held = live(&mut self.rooms, room)?;
		held.lines.insert(key);
		let publications_changed = held.threads.note(place, id);
		self.lines.insert(
			key,
			Line {
				room: room.clone(),
				line,
				shown: shown.clone(),
				kept,
			},
		);
		if let Some(token) = kept {
			self.kept_lines.insert(token, key);
		}
		// A line says its author stopped typing. A member's client clears that
		// flag when the line arrives, so the lease ends here with no notice of
		// its own.
		if let Some(author) = self.rooms.get(room).and_then(|room| room.member(membership)) {
			author.typing_until.set(0);
		}
		self.broadcast_line(
			room,
			&mut effects,
			Notice::Line {
				line: shown,
				marker: Some((ChangeKind::Said, id)),
				files: blobs,
			},
			receipt,
		);
		if publications_changed {
			self.broadcast(room, &mut effects, Notice::ThreadPublicationsChanged, None);
		}
		mutation.effects = effects;
		Ok((key, mutation))
	}

	/// Admit one file and name the upload the adapter mints for it.
	pub fn attach(
		&mut self,
		room: &RoomKey,
		membership: MembershipKey,
		description: FileDescription,
		monotonic_ms: u64,
	) -> Result<UploadKey, Refusal> {
		self.file_time(monotonic_ms)?;
		let member = participant(&self.rooms, room, membership)?;
		let uploader = member.connection;
		let upload = self.files.attach(&member.files, description).map_err(Refusal::plain)?;
		let key = UploadKey(self.next_id());
		self.uploads.insert(
			key,
			Upload {
				room: room.clone(),
				upload,
				uploader,
			},
		);
		Ok(key)
	}

	pub fn typing(&self, room: &RoomKey, membership: MembershipKey, on: bool) -> Result<Effects<C, R>, Refusal> {
		self.typing_at(room, membership, on, 0)
	}
	/// A receiver expires its own indicator. The server keeps only one scalar
	/// lease per live member, no timer or queue of transient states. The lease
	/// lasts as long as a reader shows the level. A start the room already
	/// holds is news again once `TYPING_REPEAT_MS` of the lease has run. A
	/// client that starts its renewal clock at a repeat the room did not relay
	/// still renews inside the lease the readers hold.
	pub fn typing_needed(
		&self,
		room: &RoomKey,
		membership: MembershipKey,
		on: bool,
		now: u64,
	) -> Result<bool, Refusal> {
		let until = participant(&self.rooms, room, membership)?.typing_until.get();
		Ok(if on {
			until <= now.saturating_add(TYPING_CLEAR_MS - TYPING_REPEAT_MS)
		} else {
			until > now
		})
	}
	pub fn typing_at(
		&self,
		room: &RoomKey,
		membership: MembershipKey,
		on: bool,
		now: u64,
	) -> Result<Effects<C, R>, Refusal> {
		if !self.typing_needed(room, membership, on, now)? {
			return Ok(Effects::default());
		}
		let member = participant(&self.rooms, room, membership)?;
		member
			.typing_until
			.set(if on { now.saturating_add(TYPING_CLEAR_MS) } else { 0 });
		let mut effects = Effects::default();
		self.broadcast(
			room,
			&mut effects,
			Notice::Typing {
				nick: member.nick.clone(),
				on,
			},
			Some(member.connection),
		);
		Ok(effects)
	}

	/// The last lines the server kept for this room, oldest first, borrowed
	/// so the adapter encodes each straight from the row the index shares.
	/// With no word they are the main stream's, with a word that thread's.
	pub fn history(
		&self,
		room: &RoomKey,
		membership: MembershipKey,
		thread: Option<ThreadWord>,
	) -> Result<impl Iterator<Item = &KeptLine> + '_, Refusal> {
		seated(&self.rooms, room, membership)?;
		let Some(history) = &self.history else {
			return Err(Refusal::plain("room membership has no method history"));
		};
		Ok(history.read(room.as_str(), HISTORY_ANSWERED, thread))
	}

	pub fn profile_needed(
		&self,
		room: &RoomKey,
		membership: MembershipKey,
		profile: &crate::room::profile::MemberProfile,
	) -> Result<bool, Refusal> {
		let member = participant(&self.rooms, room, membership)?;
		Ok(member.profile.as_deref() != (!profile.is_empty()).then_some(profile))
	}

	pub fn set_profile(
		&mut self,
		room: &RoomKey,
		membership: MembershipKey,
		profile: crate::room::profile::MemberProfile,
	) -> Result<Effects<C, R>, Refusal> {
		let mut effects = Effects::default();
		if self.profile_needed(room, membership, &profile)? {
			let member = live(&mut self.rooms, room)?.member_mut(membership).ok_or_else(ended)?;
			member.profile = (!profile.is_empty()).then(|| alloc::sync::Arc::new(profile));
			let notice = Notice::Profile {
				nick: member.nick.clone(),
				profile: member.profile.clone(),
			};
			self.broadcast(room, &mut effects, notice, None);
		}
		Ok(effects)
	}

	pub fn away_needed(&self, room: &RoomKey, membership: MembershipKey, why: &str) -> Result<bool, Refusal> {
		let member = participant(&self.rooms, room, membership)?;
		if why.encode_utf16().count() > MAX_AWAY {
			return Err(Refusal::plain("away reason exceeds its limit"));
		}
		Ok(member.away != why)
	}
	pub fn away(&mut self, room: &RoomKey, membership: MembershipKey, why: &str) -> Result<Effects<C, R>, Refusal> {
		participant(&self.rooms, room, membership)?;
		if why.encode_utf16().count() > MAX_AWAY {
			return Err(Refusal::plain(format!(
				"an away reason may be at most {MAX_AWAY} characters"
			)));
		}
		let held = live(&mut self.rooms, room)?;
		let member = held.member_mut(membership).ok_or_else(ended)?;
		if member.away == why {
			return Ok(Effects::default());
		}
		member.away = why.into();
		let nick = member.nick.clone();
		let mut effects = Effects::default();
		self.broadcast(room, &mut effects, Notice::Away { nick, why: why.into() }, None);
		Ok(effects)
	}

	pub fn leave(&mut self, room: &RoomKey, membership: MembershipKey) -> Result<Effects<C, R>, Refusal> {
		seated(&self.rooms, room, membership)?;
		Ok(self.leave_member(room, membership, None, Departure::Left))
	}
	/// The seat `connection` holds in `entrance`'s room, given up through the
	/// entrance when the join that took it carried `join`. A join that landed
	/// unseen left its caller such a seat and no reference to it. The gate need
	/// not be open, because the caller only ends its own seat. Refuses with
	/// `NotRoomMember` when the connection holds no seat there or a later join
	/// replaced it, so a stale leave never ends a seat another join took.
	pub fn leave_through(
		&mut self,
		connection: C,
		entrance: &Entrance,
		join: &crate::room::join_token::JoinToken,
	) -> Result<Effects<C, R>, Refusal> {
		let membership = self
			.rooms
			.get(&entrance.room)
			.and_then(|room| room.member_of(connection))
			.filter(|member| member.join == *join)
			.map(|member| member.key)
			.ok_or_else(Refusal::no_seat)?;
		Ok(self.leave_member(&entrance.room, membership, None, Departure::Left))
	}
	/// Internal lifetime retirement selects an exact minted seat. An absent
	/// seat is already retired. Neither a reused nickname nor another room's
	/// generation can inherit this key. Ordinary `leave` still checks admission.
	pub fn retire_membership(&mut self, room: &RoomKey, membership: MembershipKey) -> Effects<C, R> {
		if seated(&self.rooms, room, membership).is_err() {
			return Effects::default();
		}
		self.leave_member(room, membership, None, Departure::Left)
	}

	/// Mint one invitation into this room generation, carrying the minter's
	/// say-so for as long as the minting membership lasts.
	pub fn mint_invitation(
		&mut self,
		room: &RoomKey,
		membership: MembershipKey,
		kind: MembershipKind,
	) -> Result<InvitationKey, Refusal> {
		let member = participant(&self.rooms, room, membership)?;
		let minter = member.connection;
		let held = &self.rooms[room];
		if held.invitations.len() >= MAX_ROOM_INVITATIONS {
			return Err(Refusal::plain(format!(
				"this room already holds {MAX_ROOM_INVITATIONS} live invitations"
			)));
		}
		let generation = held.entry_id.clone();
		let key = InvitationKey(self.next_id());
		live(&mut self.rooms, room)?.invitations.insert(key);
		self.invitations.insert(
			key,
			Invitation {
				room: room.clone(),
				generation,
				minter,
				kind,
				admission: Default::default(),
			},
		);
		Ok(key)
	}

	/// Claim an invitation with a receipt. The first receipt wins. The same
	/// receipt may claim again after a lost answer, another is refused.
	pub fn claim_invitation(&mut self, key: InvitationKey, receipt: &str) -> Result<Entrance, Refusal> {
		let ended = || Refusal::coded(FailureCode::InvitationEnded, "this room invitation has ended");
		let invitation = self.invitations.get_mut(&key).ok_or_else(ended)?;
		let current = self
			.rooms
			.get(&invitation.room)
			.is_some_and(|room| room.entry_id == invitation.generation);
		if !current {
			return Err(ended());
		}
		invitation.admission.claim(receipt)?;
		Ok(Entrance {
			room: invitation.room.clone(),
			durable: None,
			kind: invitation.kind,
			gate: Gate::Invitation(key),
		})
	}
}
