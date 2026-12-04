//! Reading standing links and watching the lifetime handed to a publishing seat.
use super::{Shared, State, refusal};
use glowcap::Argument;
use rooms_application::{
	room::{links::LineLink, place::ThreadWord, threads},
	server::rooms::{MembershipKey, RoomKey},
};
use rooms_runtime::platform::OwnedTask;
use std::rc::Rc;

pub(super) fn read(
	state: &mut State,
	room: &RoomKey,
	membership: MembershipKey,
	connection: u64,
	args: &[Argument],
) -> Result<Argument, String> {
	let after = match args {
		[] => None,
		[Argument::String(word)] => Some(ThreadWord::new(word).map_err(|_| "threadPublications takes a thread word")?),
		_ => return Err("threadPublications takes at most a thread word".into()),
	};
	state.admit_work(connection, rooms_application::admission::Class::Read, 1)?;
	let mut rows: Vec<_> = state
		.rooms
		.thread_publications(room, membership)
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

pub(super) fn publish(
	shared: &Shared,
	state: &mut State,
	room: &RoomKey,
	membership: MembershipKey,
	connection: u64,
	args: &[Argument],
) -> Result<Argument, String> {
	let [
		Argument::String(key),
		Argument::String(kind),
		Argument::String(link),
		Argument::Reference(lifetime),
	] = args
	else {
		return Err("publishThread takes a publication key, kind, link and lifetime capability".into());
	};
	let key = threads::PublicationKey::parse(key).ok_or("invalid thread publication key")?;
	let link = LineLink::new(kind, link).map_err(String::from)?;
	state.admit_transient(connection, room)?;
	let state_host = state.host.clone();
	let effects = state
		.rooms
		.publish_thread(room, membership, &key, link, |incarnation| {
			let state = Rc::downgrade(shared);
			let room = room.clone();
			let word = key.word();
			let ended = state_host.send(lifetime, threads::LIFETIME_ENDED, &[]);
			OwnedTask::spawn_local(async move {
				// Fulfillment, refusal, and connection loss all end this publication.
				let _ = ended.await;
				if let Some(state) = state.upgrade() {
					let mut state = state.borrow_mut();
					let effects = state.rooms.end_thread_publication(&room, word, &incarnation);
					state.apply_rooms(effects);
				}
			})
		})
		.map_err(refusal)?;
	state.apply_rooms(effects);
	Ok(Argument::Void)
}
