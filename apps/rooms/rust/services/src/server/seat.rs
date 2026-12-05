//! Operations on one live room seat. The capability identifies the
//! membership. No nickname, account, or calling-session lookup authorizes an
//! act. The seat is minted before its membership is filed, so it answers
//! nothing until the policy has named it.
use super::{
	invitations,
	rooms::{managed_identity, room_durable_name},
	state::{Shared, State},
};
use glowcap::{Argument, current_session};
use rooms_application::{
	bridge,
	failure::FailureCode,
	room::{
		ArgumentView, author,
		authority::{MANAGED_IDENTITY, ROOM_IDENTITY},
		history::{VERB as HISTORY, row},
		invitation::MINT,
		links::LineLink,
		membership::{AWAY, LEAVE, TYPING},
		place::ThreadWord,
		policy::MembershipKind,
		post, threads,
	},
	server::rooms::{MembershipKey, RoomKey},
};
use rooms_glowcap::{Arguments, Value};
use std::{cell::Cell, rc::Rc};

const KIND: &str = rooms_application::protocol_data::MEMBERSHIP_KIND;

pub(super) fn refusal(refusal: rooms_application::server::rooms::Refusal) -> String {
	refusal.reason()
}

/// The membership a facet was minted for. Its cell fills before the seat is
/// answered, and the room table says whether that membership still stands.
pub(super) fn current(membership: &Cell<Option<MembershipKey>>) -> Result<MembershipKey, String> {
	membership
		.get()
		.ok_or_else(|| FailureCode::NotRoomMember.line("this room membership has ended"))
}

/// The membership a call on one of its facets is for, and the session it
/// arrived on. Shared by the seat and the files facet, so both refuse a
/// capability argument, an ended membership, and a sessionless caller in
/// the same words. `what` names the facet in those refusals.
pub(super) fn admitted(
	membership: &Cell<Option<MembershipKey>>,
	what: &str,
	verb: &str,
	args: &[Argument],
) -> Result<(MembershipKey, glowcap::Session), String> {
	if args.iter().any(|arg| Value(arg).contains_capability()) {
		return Err(format!("{what} {verb} does not take capability arguments"));
	}
	let membership = current(membership)?;
	let session = current_session()
		.map_err(|e| e.to_string())?
		.ok_or_else(|| format!("a {what} is reachable only over a session"))?;
	Ok((membership, session))
}

/// One observer or participant facet for one exact membership. Files go
/// through the separate facet `files::facet` answers, handed over at
/// subscribe only where the room can hold them.
pub(super) fn seat(
	shared: Shared,
	room: RoomKey,
	membership: Rc<Cell<Option<MembershipKey>>>,
) -> impl FnMut(Option<&str>, &[Argument]) -> Result<Argument, String> {
	move |verb, args| {
		let verb = verb.ok_or("direct invocation is not supported")?;
		let (membership, session) = admitted(&membership, "room membership", verb, args)?;
		let mut state = shared.borrow_mut();
		let connection = state.admit(session.borrowed());
		let posting = post::LINE.shape(verb);
		if matches!(verb, LEAVE | threads::WITHDRAW) {
			state.admit_work(connection, rooms_application::admission::Class::Cleanup, 1)?;
		} else if posting.is_none() {
			state.ingress(connection)?;
		}
		let text = |at: usize| args.get(at).and_then(Argument::as_str);
		if let Some(shape) = posting {
			let trailing = shape == post::Shape::Plain && args.len() > 1;
			let posted = super::receipts::Post {
				shared: &shared,
				room: &room,
				membership,
				session: &session,
				connection,
				args,
				shape,
			};
			return posted.say(
				&mut state,
				|| {
					if trailing {
						return FailureCode::BadAttachment
							.line("post carries trailing args; attach a file with attach()");
					}
					post::Invalid::Fields.into()
				},
				|rooms, said, carried, delivery| {
					rooms.post_delivered(&room, membership, said, carried, State::wall_clock(), delivery)
				},
			);
		}
		match verb {
			bridge::ASK if args.is_empty() => Ok(Argument::Void),
			KIND => {
				if !args.is_empty() {
					return Err("membershipKind takes no arguments".into());
				}
				Ok(state
					.rooms
					.membership_kind(&room, membership)
					.map_err(refusal)?
					.as_str()
					.into())
			}
			// The seat says which room it is in, as an entrance does, so a member
			// who came in by name or invitation can prove a handed manager or
			// moderator link belongs to this room. Both answers are correlators,
			// never a way in.
			MANAGED_IDENTITY => {
				if !args.is_empty() {
					return Err("managedRoomIdentity takes no arguments".into());
				}
				state.rooms.membership_kind(&room, membership).map_err(refusal)?;
				let durable = room_durable_name(&state, &room, None);
				Ok(managed_identity(&state, &durable))
			}
			ROOM_IDENTITY => {
				if !args.is_empty() {
					return Err("roomIdentity takes no arguments".into());
				}
				state.rooms.membership_kind(&room, membership).map_err(refusal)?;
				let durable = room_durable_name(&state, &room, None);
				// A room with no link answers an empty text, which the client
				// reads as a room that answered no identity.
				Ok(state.published_room_identity(&durable)?.unwrap_or_default().into())
			}
			author::READ if args.is_empty() => Ok(state
				.rooms
				.membership_author(&room, membership)
				.map_err(refusal)?
				.to_string()
				.into()),
			threads::PUBLICATIONS => {
				let after = match (text(0), args.len()) {
					(_, 0) => None,
					(Some(word), 1) => {
						Some(ThreadWord::new(word).map_err(|_| "threadPublications takes a thread word")?)
					}
					_ => return Err("threadPublications takes at most a thread word".into()),
				};
				state.admit_work(connection, rooms_application::admission::Class::Read, 1)?;
				let mut rows: Vec<_> = state
					.rooms
					.thread_publications(&room, membership)
					.map_err(refusal)?
					.filter(|row| after.is_none_or(|after| row.word > after))
					.collect();
				rows.sort_unstable_by_key(|row| row.word);
				Ok(Argument::List(
					rows.into_iter()
						.take(threads::PUBLICATION_PAGE)
						.map(|row| {
							Argument::List(vec![
								row.word.to_string().into(),
								row.author.to_string().into(),
								row.nick.into(),
								row.link.kind().as_str().into(),
								row.link.link().into(),
							])
						})
						.collect(),
				))
			}
			threads::PUBLISH | threads::WITHDRAW => {
				let (key, link) = match (verb, text(0), text(1), text(2), args.len()) {
					(threads::PUBLISH, Some(key), Some(kind), Some(link), 3) => {
						(key, Some(LineLink::new(kind, link).map_err(String::from)?))
					}
					(threads::WITHDRAW, Some(key), _, _, 1) => (key, None),
					(threads::PUBLISH, ..) => return Err("publishThread takes a publication key, kind and link".into()),
					_ => return Err("withdrawThreadPublication takes one publication key".into()),
				};
				let key = threads::PublicationKey::parse(key).ok_or("invalid thread publication key")?;
				if verb == threads::PUBLISH {
					state.admit_transient(connection, &room)?;
				}
				let effects = state
					.rooms
					.publish_thread(&room, membership, &key, link)
					.map_err(refusal)?;
				state.apply_rooms(effects);
				Ok(Argument::Void)
			}

			MINT => {
				let (Some(kind), 1) = (text(0).and_then(MembershipKind::parse), args.len()) else {
					return Err("mintInvitation takes one observer or participant membership kind".into());
				};
				state.rooms.require_participant(&room, membership).map_err(refusal)?;
				state.admit_work(connection, rooms_application::admission::Class::Create, 1)?;
				let key = state.rooms.mint_invitation(&room, membership, kind).map_err(refusal)?;
				let invitation = session
					.spawn_owned(invitations::invitation(shared.clone(), key))
					.map_err(|e| e.to_string())?;
				Ok(Argument::Reference(invitation))
			}
			TYPING => {
				let (Some(on), 1) = (args.first().and_then(Argument::as_bool), args.len()) else {
					return Err("typing needs one boolean".into());
				};
				let now = state.now();
				if !state.rooms.typing_needed(&room, membership, on, now).map_err(refusal)? {
					state
						.admission
						.coalesced(rooms_application::admission::Class::RoomTransient);
					return Ok(Argument::Void);
				}
				state.admit_transient(connection, &room)?;
				let effects = state.rooms.typing_at(&room, membership, on, now).map_err(refusal)?;
				state.apply_rooms(effects);
				Ok(Argument::Void)
			}
			rooms_application::protocol_data::ROOM_MEMBERS if args.is_empty() => {
				state.admit_work(connection, rooms_application::admission::Class::Read, 1)?;
				let members = state.rooms.room_members(&room, membership).map_err(refusal)?;
				Ok(Argument::List(
					members
						.map(|member| {
							Argument::List(vec![
								member.name.into(),
								member.member_kind.as_str().into(),
								member.about.into(),
							])
						})
						.collect(),
				))
			}
			HISTORY => {
				// No word asks for the main stream, one word for that thread.
				let thread = match (text(0), args.len()) {
					(_, 0) => None,
					(Some(word), 1) => Some(
						rooms_application::room::place::ThreadWord::new(word)
							.map_err(|_| "history takes a thread word")?,
					),
					_ => return Err("history takes at most a thread word".into()),
				};
				state.admit_work(connection, rooms_application::admission::Class::Read, 1)?;
				let lines = state.rooms.history(&room, membership, thread).map_err(refusal)?;
				Ok(Argument::List(
					lines
						.into_iter()
						.map(|line| {
							let parts = rooms_application::room::tail::Line {
								author: None,
								previews: &line.previews,
								links: &line.links,
								place: line.place,
								act: line.act.as_ref(),
							};
							row::<Arguments>(line.id, &line.from, &line.text, line.at, &parts)
						})
						.collect(),
				))
			}
			rooms_application::room::profile::SET_PROFILE => {
				let (Some(kind), Some(about), 2) = (text(0), text(1), args.len()) else {
					return Err("setProfile needs a kind and a description".into());
				};
				let profile = rooms_application::room::profile::MemberProfile::parse(kind, about)
					.ok_or("invalid room member profile")?;
				if !state
					.rooms
					.profile_needed(&room, membership, &profile)
					.map_err(refusal)?
				{
					state
						.admission
						.coalesced(rooms_application::admission::Class::RoomTransient);
					return Ok(Argument::Void);
				}
				state.admit_transient(connection, &room)?;
				let effects = state.rooms.set_profile(&room, membership, profile).map_err(refusal)?;
				state.apply_rooms(effects);
				Ok(Argument::Void)
			}
			AWAY => {
				let (Some(why), 1) = (text(0), args.len()) else {
					return Err("away needs one reason".into());
				};
				if !state.rooms.away_needed(&room, membership, why).map_err(refusal)? {
					state
						.admission
						.coalesced(rooms_application::admission::Class::RoomTransient);
					return Ok(Argument::Void);
				}
				state.admit_transient(connection, &room)?;
				let effects = state.rooms.away(&room, membership, why).map_err(refusal)?;
				state.apply_rooms(effects);
				Ok(Argument::Void)
			}
			LEAVE => {
				if !args.is_empty() {
					return Err("leave takes no arguments".into());
				}
				let effects = state.rooms.retire_membership(&room, membership);
				state.apply_rooms(effects);
				Ok(Argument::Void)
			}
			_ => Err(format!("room membership has no method {verb}")),
		}
	}
}
