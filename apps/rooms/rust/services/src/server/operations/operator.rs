//! The Rooms operator capability: the inventories under one revision, the
//! search that cuts them, the acts each row offers, the stewardship verbs,
//! and the held ask that answers when anything moved. The policy in
//! `rooms_application::server::operations::operator` decides. This reads the
//! live state into it and performs what it names.
mod acts;
mod batch;
mod chosen;

use super::super::{
	authority, history, irc, rooms,
	state::{Shared, State},
};
use glowcap::{Argument, Session, current_session};
use rooms_application::{
	failure::FailureCode,
	room::stewardship::Kind,
	server::{
		document::MAX_DURABLE_ROOM,
		history::admits_room,
		operations::{
			faces,
			journal::Journal,
			operator::{
				self, Category, Filter, ForgetAsk, MAX_PAGE, ResetScope, SnapshotAsk, inventory::View, page,
				read_snapshot, rows, verbs,
			},
		},
	},
};
use rooms_glowcap::Value;

pub(super) fn behavior(shared: Shared) -> impl FnMut(Option<&str>, &[Argument]) -> Result<Argument, String> {
	let console = super::deployment::Console::configured();
	move |verb, args| {
		let verb = verb.ok_or("direct invocation is not supported")?;
		let session = current_session()
			.map_err(|e| e.to_string())?
			.ok_or("the Rooms operator is reachable only over a session")?;
		if super::carries_capability(args) {
			return Err(format!("Rooms operator {verb} does not take capability arguments"));
		}
		let connection = shared.borrow_mut().admit(session.borrowed());
		let values: Vec<Value<'_>> = rooms_glowcap::values(args).collect();
		match verb {
			verbs::DEPLOYMENT if args.is_empty() => console.snapshot(),
			verbs::REQUEST_DEPLOYMENT => console.request(operator::one_text(&values, "expected a deployment request")?),
			verbs::SNAPSHOT => snapshot(&shared, connection, &values),
			verbs::RETIRE_MATCHING => batch::retire_matching(&shared, connection, &values),
			verbs::RETIRE_CHOSEN => chosen::retire(&shared, connection, &values),
			verbs::CHANGED_SINCE => changed_since(&shared, connection, &values),
			verbs::REVOKE_ROOM_LINK => {
				let (name, version) = operator::read_revoke_link(&values)?;
				let state = shared.borrow();
				let name = owned_room(&state, &name)?;
				if let Some(version) = version {
					link_as_shown(&state, &name, &version)?;
				}
				let token = state
					.links
					.swiss(Kind::Room, &name)
					.ok_or_else(|| {
						FailureCode::AlreadyGone.line(format_args!("this server has no room link for \"{name}\""))
					})?
					.to_owned();
				authority::revoke(&state, Kind::Room, token)
			}
			verbs::REVOKE_ROOM_AUTHORITY => {
				let (kind, token) = operator::two_texts(
					&values,
					"revokeRoomAuthority takes a room authority kind and publication token",
				)?;
				let kind = Kind::parse(&kind)
					.ok_or("revokeRoomAuthority takes a room authority kind and publication token")?;
				if kind == Kind::Steward {
					let publication = irc::authority::by_token(&shared.borrow(), &token);
					if let Some(publication) = publication {
						return irc::authority::change(&shared, publication, Some(token), false);
					}
				}
				authority::revoke(&shared.borrow(), kind, token)
			}
			verbs::REVOKE_NICK => {
				let (nick, id) = operator::two_texts(&values, "revokeNick takes a nickname and session id")?;
				let mut state = shared.borrow_mut();
				acts::revoke_nick(&mut state, connection, &nick, &id)?;
				Ok(Argument::Void)
			}
			verbs::DISCONNECT_SESSION => {
				let id = operator::one_text(&values, "disconnectSession takes one session id")?;
				batch::disconnect_session(&shared, connection, id)
			}
			verbs::REMOVE_ROOM => {
				let id = operator::one_text(&values, "removeOperatorRoom takes one room id")?;
				batch::remove_room(&shared, connection, id)
			}
			verbs::RELEASE_REFERENCE => {
				let id = operator::one_text(&values, "releaseOperatorReference takes one reference id")?;
				batch::release_reference(&shared, connection, id)
			}
			verbs::CLEAR_TROUBLE => {
				if !args.is_empty() {
					return Err("clearOperatorTrouble takes no arguments".into());
				}
				let state = shared.borrow();
				if state.journal.borrow_mut().clear() {
					state.changed();
				}
				Ok(Argument::Void)
			}
			verbs::RESET_SCOPE => {
				let scope = operator::one_text(&values, "resetOperatorScope takes one scope")?;
				let scope = ResetScope::parse(&scope).ok_or("unknown operator reset scope")?;
				batch::reset(&shared, connection, scope)
			}
			verbs::GIVE_STEWARD | verbs::ISSUE_MANAGER => {
				let kind = link_kind(verb);
				let name = operator::one_text(&values, "issuing a link takes one durable room name")?;
				let publication = irc::authority::named(&shared.borrow(), &name);
				if let Some(publication) = publication {
					return match kind {
						Kind::Steward => irc::authority::change(&shared, publication, None, true),
						_ => Err(bridge_has_no_manager()),
					};
				}
				let state = shared.borrow();
				let name = owned_room(&state, &name)?;
				issue(&state, kind, name)
			}
			verbs::FORGET_ROOM => {
				let ask = operator::read_forget(&values)?;
				let state = shared.borrow();
				let ask = forgettable(&state, ask)?;
				forget(&state, ask)
			}
			verbs::GIVE_MANAGER => {
				let identity = operator::one_text(&values, "giveManager takes one room management identity")?;
				if identity.is_empty() {
					return Err("giveManager takes one room management identity".into());
				}
				let state = shared.borrow();
				let name = state.manager_name(&identity)?;
				let (held, published) = (name.clone(), name.clone());
				authority::submit(
					state.authority_writer.reserve()?,
					verbs::GIVE_MANAGER,
					move |state| Ok(state.authority.remembered(&held, false, true, None)?),
					move |state, caller| {
						state.publish_room(&published)?;
						let manager = state.publish_manager(&published)?;
						Ok(state.link_for(&manager, Some(caller))?.into())
					},
				)
			}
			verbs::REVOKE_STEWARD | verbs::REVOKE_MANAGER => {
				let kind = link_kind(verb);
				let name = operator::one_text(&values, "revoking a link takes one durable room name")?;
				let publication = irc::authority::named(&shared.borrow(), &name);
				if let Some(publication) = publication {
					if kind != Kind::Steward {
						return Err(bridge_has_no_manager());
					}
					let token = irc::authority::token(&publication)
						.ok_or_else(|| FailureCode::NotSteward.line("This IRC room has no issued moderator link."))?;
					return irc::authority::change(&shared, publication, Some(token), true);
				}
				let state = shared.borrow();
				let name = owned_room(&state, &name)?;
				revoke(&state, kind, &name)
			}
			_ => Err(format!("Rooms operator has no method {verb}")),
		}
	}
}

/// The link an operator verb issues or revokes.
fn link_kind(verb: &str) -> Kind {
	if verb == verbs::GIVE_STEWARD || verb == verbs::REVOKE_STEWARD {
		Kind::Steward
	} else {
		Kind::Manager
	}
}
fn link_word(kind: Kind) -> &'static str {
	match kind {
		Kind::Room => "room",
		Kind::Steward => "moderator",
		Kind::Manager => "manager",
	}
}
fn bridge_has_no_manager() -> String {
	FailureCode::NotSteward.line("An IRC room is run by its bridge and takes no manager link.")
}

/// Issue `kind`'s link for `name`: a fresh generation when none stands, or
/// the standing one published again when its host publication failed. The
/// room's own link stands with it, because either link governs a room people
/// can enter.
fn issue(state: &State, kind: Kind, name: String) -> Result<Argument, String> {
	let steward = kind == Kind::Steward;
	let verb = if steward {
		verbs::GIVE_STEWARD
	} else {
		verbs::ISSUE_MANAGER
	};
	let (held, published) = (name.clone(), name);
	authority::submit(
		state.authority_writer.reserve()?,
		verb,
		move |state| Ok(state.authority.remembered(&held, steward, !steward, None)?),
		move |state, caller| {
			state.publish_room(&published)?;
			if steward {
				state.publish_steward(&published)?;
			} else {
				state.publish_manager(&published)?;
			}
			stewardship_row(state, &published, caller)
		},
	)
}

/// Revoke `kind`'s standing link for `name`, so every copy stops at once.
fn revoke(state: &State, kind: Kind, name: &str) -> Result<Argument, String> {
	let (verb, held) = match kind {
		Kind::Steward => (verbs::REVOKE_STEWARD, state.authority.has_steward(name)),
		_ => (verbs::REVOKE_MANAGER, state.authority.has_manager(name)),
	};
	if !held {
		return Err(
			FailureCode::NotSteward.line(format_args!("Room \"{name}\" has no issued {} link.", link_word(kind)))
		);
	}
	let token = state
		.links
		.swiss(kind, name)
		.ok_or_else(|| format!("Room \"{name}\" has no published {} link.", link_word(kind)))?
		.to_owned();
	let (prepare, commit) = authority::revocation(kind, token.clone(), None);
	authority::submit(
		state.authority_writer.reserve()?,
		verb,
		prepare,
		move |state, caller| {
			let name = state.links.resolve(kind, &token)?;
			commit(state)?;
			stewardship_row(state, &name, caller)
		},
	)
}

/// Forget `name` entirely: anyone in the live room is removed, every link
/// the server published for it stops at once, its record goes, and its
/// name is free. The row answers nothing because there is no row left. A
/// room that is not as `ask` says by then is refused and stays.
fn forget(state: &State, ask: ForgetAsk) -> Result<Argument, String> {
	let reserved = history::reserve_worker(state)?;
	let name = ask.name.clone();
	let prepare = prepare_forget(ask);
	authority::queue::submit_forget(
		state.authority_writer.reserve()?,
		verbs::FORGET_ROOM,
		reserved,
		prepare,
		retire_forgotten(name),
	)
}

fn prepare_forget(
	ask: ForgetAsk,
) -> impl FnOnce(
	&State,
) -> Result<
	(
		Option<rooms_application::server::links::Authority>,
		rooms_application::server::rooms::RoomKey,
	),
	String,
> {
	move |state| {
		let name = &ask.name;
		let key = forgotten_key(state, name)?;
		if let Some(version) = &ask.version
			&& *version != faces::room_version(&state.rooms, &state.authority, name)
		{
			return Err("This room changed after you chose it, so it stays. Choose it again to forget it.".into());
		}
		if ask.only_empty {
			nobody_in(state.rooms.face_by_key(&key).map_or(0, |room| room.members))?;
		}
		Ok((state.authority.with_room_forgotten(name)?, key))
	}
}

/// The one room `name` files its records under. A public room can be named like
/// a private room's key, and records under that text do not say which of the
/// two they belong to, so forgetting either is refused.
fn forgotten_key(state: &State, name: &str) -> Result<rooms_application::server::rooms::RoomKey, String> {
	let durable = rooms::durable_key(name);
	let public = rooms_application::server::rooms::RoomKey::public(name);
	if public == durable || state.rooms.face_by_key(&public).is_none() {
		return Ok(durable);
	}
	if state.authority.owned_name(name).is_some() || state.rooms.face_by_key(&durable).is_some() {
		return Err("Two rooms share this name, so forgetting one could erase the other.".into());
	}
	Ok(public)
}

/// Whether retirement stopped before or after the change committed.
pub(in crate::server) enum RetireError {
	/// The row is not as it was chosen, or was never one to retire. The rows
	/// after it still go.
	Refused(String),
	/// The directory could not do this act, and would fail the next one too.
	Failed(String),
	/// The room is gone, but its cleanup failed.
	Unfinished(String),
}

impl From<RetireError> for String {
	fn from(kept: RetireError) -> Self {
		match kept {
			RetireError::Refused(reason) | RetireError::Failed(reason) | RetireError::Unfinished(reason) => reason,
		}
	}
}

/// Refuse to revoke a link of `name` made since its row showed `version`.
fn link_as_shown(state: &State, name: &str, version: &str) -> Result<(), String> {
	if state.authority.room_link_active(name) && version != faces::link_version(&state.authority, name) {
		return Err(
			"This room has a new link since you chose it, so the new one stays. Choose it again to revoke it.".into(),
		);
	}
	Ok(())
}

/// Refuse an act meant for an empty room on one with `members` in it.
pub(in crate::server) fn nobody_in(members: usize) -> Result<(), String> {
	if members > 0 {
		return Err("Someone joined a room you chose while it was empty, so it stays.".into());
	}
	Ok(())
}

fn retire_forgotten(name: String) -> impl FnOnce(&mut State, &rooms_application::server::rooms::RoomKey) {
	move |state, key| {
		let effects = state.rooms.retire_room(key, acts::ROOM_REMOVED);
		state.rooms.forget_history(key);
		state.apply_rooms(effects);
		for kind in [Kind::Room, Kind::Steward, Kind::Manager] {
			if let Some(token) = state.unpublish(kind, &name) {
				state.authority_ended(&name, kind, &token);
			}
		}
	}
}

/// The durable name an operator verb acts on: a live room's, or one this
/// server holds a link or record under, matched the way links fold names.
/// The room list reads the same set, so every row it shows can be acted on.
fn owned_room(state: &State, asked: &str) -> Result<String, String> {
	if !admits_room(asked) {
		return Err(FailureCode::RoomTooLong.line(format_args!("A room name is 1 to {MAX_DURABLE_ROOM} characters.")));
	}
	faces::owned_name(&state.rooms, &state.authority, asked)
		.ok_or_else(|| FailureCode::NoSuchRoom.line(format_args!("This server owns no room named \"{asked}\".")))
}

/// `ask` for the room this server files under its name.
fn forgettable(state: &State, ask: ForgetAsk) -> Result<ForgetAsk, String> {
	if irc::authority::named(state, &ask.name).is_some() {
		return Err(FailureCode::NotSteward.line("An IRC room is run by its bridge. Remove the bridge to forget it."));
	}
	Ok(ForgetAsk {
		name: forgettable_room(state, &ask.name)?,
		..ask
	})
}

/// The durable name Forget acts on: an owned room's, or a name whose kept
/// lines are all this server still holds of it, as a factory reset leaves
/// them. With retention off, the kept file is all that remembers them.
fn forgettable_room(state: &State, asked: &str) -> Result<String, String> {
	owned_room(state, asked).or_else(|refused| {
		if !admits_room(asked) {
			return Err(refused);
		}
		let key = rooms::durable_key(asked);
		let kept = match &state.idle_history {
			Some(directory) => history::kept_file(directory, &key)?,
			None => state.rooms.holds_history(&key),
		};
		kept.then(|| asked.to_owned()).ok_or(refused)
	})
}

/// The row `name` answers after a change, listed or not: revoking the last
/// link of a room nobody is in answers a row with no link and no place in
/// the inventory.
fn stewardship_row(state: &State, name: &str, caller: &Session) -> Result<Argument, String> {
	let row = faces::stewardship_row(
		&state.rooms,
		&state.authority,
		|kind, name| state.held_link(kind, name, Some(caller)),
		name,
	);
	Ok(rows::wire_stewardship::<rooms_glowcap::Arguments>(&row))
}

/// The inventories' view of the live state, for `connection`'s read.
/// `journal` is the caller's borrow of the state's ring.
fn view<'a>(state: &'a State, journal: &'a Journal, connection: u64) -> Result<View<'a, u64, glowcap::Ref>, String> {
	Ok(View {
		rooms: &state.rooms,
		directory: &state.policy,
		authority: &state.authority,
		sessions: state
			.session_faces()
			.map(|face| operator::inventory::SessionRow {
				arrival: face.connection,
				id: face.id,
				transport: face.transport,
				nick: face.nick,
				connection: face.connection,
			})
			.collect(),
		caller: connection,
		journal,
		foreign: super::peering::faces(state),
		irc: irc::operator::faces(state)?,
	})
}

/// One category's sources, read fresh.
fn sources(
	state: &State,
	connection: u64,
	category: Category,
) -> Result<Vec<page::Source<rows::Row, operator::inventory::Act>>, String> {
	let journal = state.journal.borrow();
	Ok(view(state, &journal, connection)?.sources(category, &|link, name| state.held_link(link, name, None)))
}

/// Resolve only the references the caller named. A missing row and a
/// protected registration (present without an act) have different outcomes.
fn reference_acts(
	state: &State,
	caller: u64,
	selected: impl Fn(&str) -> bool,
) -> Result<impl Iterator<Item = (String, Option<operator::inventory::Act>)>, String> {
	let journal = state.journal.borrow();
	Ok(view(state, &journal, caller)?
		.references(selected)
		.into_iter()
		.filter_map(|source| match source.row {
			rows::Row::Reference { id, .. } => Some((id, source.retire)),
			_ => None,
		}))
}

fn page_of(
	view: &View<'_, u64, glowcap::Ref>,
	state: &State,
	category: Category,
	ask: (Option<&page::Key>, u64, &str, &Filter),
) -> page::Page<rows::Row> {
	let (after, limit, query, filter) = ask;
	page::query_page(
		view.sources(category, &|link, name| state.held_link(link, name, None))
			.into_iter()
			.filter(|source| filter.shows(category, &source.row)),
		query,
		after,
		limit,
	)
}

fn snapshot(shared: &Shared, connection: u64, values: &[Value<'_>]) -> Result<Argument, String> {
	let state = shared.borrow();
	let ask = read_snapshot(values)?;
	let journal = state.journal.borrow();
	let view = view(&state, &journal, connection)?;
	let revision = state.operator.borrow().current();
	match ask {
		SnapshotAsk::Whole { query, filter } => {
			let pages =
				operator::whole_pages(|category| page_of(&view, &state, category, (None, MAX_PAGE, &query, &filter)));
			Ok(rows::wire_whole::<rooms_glowcap::Arguments>(revision, &pages))
		}
		SnapshotAsk::Page {
			category,
			after,
			limit,
			query,
			filter,
		} => {
			let page = page_of(&view, &state, category, (after.as_ref(), limit, &query, &filter));
			Ok(rows::wire_page::<rooms_glowcap::Arguments>(revision, &page))
		}
	}
}

/// Answer the revision once the lists move past the one the caller holds.
/// An ask nothing passes within `HOLD_MS` is answered with nothing, so the
/// caller asks again and no answer outlives the bound it waits.
fn changed_since(shared: &Shared, connection: u64, values: &[Value<'_>]) -> Result<Argument, String> {
	use rooms_application::room::ArgumentView;
	let [since] = values else {
		return Err(format!("{} takes the revision its caller holds", verbs::CHANGED_SINCE));
	};
	let since = since
		.integer()
		.and_then(|n| u64::try_from(n).ok())
		.ok_or_else(|| format!("{} takes the revision its caller holds", verbs::CHANGED_SINCE))?;
	let mut state = shared.borrow_mut();
	if let Some(revision) = state.operator.borrow().moved(since) {
		return Ok(Argument::Integer(revision as i64));
	}
	let (wake, woken) = tokio::sync::oneshot::channel();
	let ask = state.operator.borrow_mut().wait(connection, since, wake)?;
	let held = shared.clone();
	let answer = super::super::answer::deferred(&state, verbs::CHANGED_SINCE, async move {
		let hold = std::time::Duration::from_millis(operator::revision::HOLD_MS);
		Ok(match tokio::time::timeout(hold, woken).await {
			Ok(Ok(revision)) => Argument::Integer(revision as i64),
			// The connection ended, and this answer has nobody to reach.
			Ok(Err(_)) => Argument::Void,
			Err(_) => {
				drop(held.borrow().operator.borrow_mut().give_up(ask));
				Argument::Void
			}
		})
	});
	match answer {
		Ok(answer) => {
			// The serving loop joins these when something else wakes it, so
			// each ask first takes the answers that have ended.
			while let Some(ended) = state.operator_asks.try_join_next() {
				if let Err(join) = ended {
					(state.reporter())(crate::server::Notice::Partner(
						rooms_platform::serving::PartnerNotice::TaskFailed(join),
					));
				}
			}
			state.operator_asks.spawn_local(answer);
			Ok(Argument::Void)
		}
		Err(refused) => {
			drop(state.operator.borrow_mut().give_up(ask));
			Err(refused)
		}
	}
}
