//! Operator mutations observe their owners' completion before reporting counts.
//! The operations worker owns the batch even after its caller disconnects.
use super::{super::document::Store, Category, ResetScope, RetireError, Shared, Value, acts, irc, sources};
use glowcap::Argument;
use rooms_application::server::operations::operator::{inventory::Act, page, read_retire, verbs};
use std::{future::Future, pin::Pin};

type Retiring = Pin<Box<dyn Future<Output = Result<(), RetireError>>>>;

pub(super) struct Notices(Shared);
impl Notices {
	pub(super) fn hold(shared: &Shared) -> Self {
		shared.borrow().operator.borrow_mut().hold();
		Self(shared.clone())
	}
}
impl Drop for Notices {
	fn drop(&mut self) {
		let state = self.0.borrow();
		let woken = state.operator.borrow_mut().release_hold();
		super::super::super::state::wake(woken);
	}
}
pub(super) fn retire_matching(shared: &Shared, caller: u64, values: &[Value<'_>]) -> Result<Argument, String> {
	let ask = read_retire(values)?;
	let state = shared.borrow();
	let shared = shared.clone();
	state.operations.later(&state, verbs::RETIRE_MATCHING, move |store| {
		Box::pin(async move {
			let _notices = Notices::hold(&shared);
			let selected = page::query_batch(
				sources(&shared.borrow(), caller, ask.category)?
					.into_iter()
					.filter(|source| ask.filter.shows(ask.category, &source.row)),
				&ask.query,
				ask.limit,
			)
			.0;
			let only_empty = ask.filter.only_empty(ask.category);
			let pending: Vec<Retiring> = selected
				.into_iter()
				.map(|act| match act {
					// A bridge is parted in its turn, and somebody can join it first.
					Act::RemoveIrc(id) => removing(&shared, &store, caller, id, only_empty),
					act => {
						let work = acts::prepare(&shared, &store, caller, act);
						Box::pin(async move { work.await.map_err(RetireError::Refused) })
					}
				})
				.collect();
			let mut retired = 0;
			let mut refused = String::new();
			for work in pending {
				match work.await {
					Ok(()) => retired += 1,
					Err(RetireError::Unfinished(reason)) => {
						retired += 1;
						refused = reason;
					}
					Err(reason) if refused.is_empty() => refused = reason.into(),
					Err(_) => {}
				}
			}
			let remaining = page::query_batch(
				sources(&shared.borrow(), caller, ask.category)?
					.into_iter()
					.filter(|source| ask.filter.shows(ask.category, &source.row)),
				&ask.query,
				0,
			)
			.1;
			Ok(Argument::List(vec![
				Argument::Integer(retired),
				Argument::Integer(remaining as i64),
				refused.into(),
			]))
		})
	})
}

pub(super) fn disconnect_session(shared: &Shared, caller: u64, id: String) -> Result<Argument, String> {
	let state = shared.borrow();
	let shared = shared.clone();
	state.operations.later(&state, verbs::DISCONNECT_SESSION, move |store| {
		Box::pin(async move {
			acts::prepare(&shared, &store, caller, Act::Disconnect(id)).await?;
			Ok(Argument::Void)
		})
	})
}

pub(super) fn remove_room(shared: &Shared, caller: u64, id: String) -> Result<Argument, String> {
	let state = shared.borrow();
	let shared = shared.clone();
	state.operations.later(&state, verbs::REMOVE_ROOM, move |store| {
		Box::pin(async move {
			removing(&shared, &store, caller, id, false).await?;
			Ok(Argument::Void)
		})
	})
}

/// Remove the room `id` names. With `only_empty`, one somebody is in by then
/// is refused and stays.
pub(super) fn removing(shared: &Shared, store: &Store, caller: u64, id: String, only_empty: bool) -> Retiring {
	let state = shared.borrow();
	if irc::operator::contains(&state, &id) {
		let (shared, store) = (shared.clone(), store.clone());
		return Box::pin(async move { irc::operator::remove(&shared, &store, &id, only_empty).await });
	}
	if only_empty {
		let room = state
			.rooms
			.room_by_entry(&id)
			.and_then(|key| state.rooms.face_by_key(key));
		if let Err(joined) = super::nobody_in(room.map_or(0, |room| room.members)) {
			return Box::pin(std::future::ready(Err(RetireError::Refused(joined))));
		}
	}
	drop(state);
	let removal = acts::prepare(shared, store, caller, Act::RemoveRoom(id));
	Box::pin(async move { removal.await.map_err(RetireError::Refused) })
}
pub(super) fn release_reference(shared: &Shared, caller: u64, id: String) -> Result<Argument, String> {
	let state = shared.borrow();
	let shared = shared.clone();
	state.operations.later(&state, verbs::RELEASE_REFERENCE, move |store| {
		Box::pin(async move {
			let (_, act) = super::reference_acts(&shared.borrow(), caller, |held| held == id)?
				.next()
				.ok_or_else(|| acts::gone("that retained reference is no longer present"))?;
			let act = act.ok_or("that nickname is this operator's own")?;
			acts::prepare(&shared, &store, caller, act).await?;
			Ok(Argument::Void)
		})
	})
}

pub(super) fn reset(shared: &Shared, caller: u64, scope: ResetScope) -> Result<Argument, String> {
	let state = shared.borrow();
	let shared = shared.clone();
	state.operations.later(&state, verbs::RESET_SCOPE, move |store| {
		Box::pin(async move {
			let _notices = Notices::hold(&shared);
			let categories: &[Category] = match scope {
				ResetScope::Links => &[Category::Links],
				ResetScope::Registrations => &[Category::Registrations],
				ResetScope::Sessions => &[Category::Sessions],
				ResetScope::Rooms => &[Category::Rooms],
				ResetScope::Runtime | ResetScope::All => {
					&[Category::Rooms, Category::Registrations, Category::Sessions]
				}
			};
			if scope == ResetScope::All {
				// Durable retirement must finish while memberships can still
				// receive authority changes. Preparing room removals already
				// mutates their state, even before their futures are awaited.
				let retirement = acts::factory_reset(&shared.borrow());
				retirement.await?;
			}
			// Read what to retire after the durable retirement. Whatever arrived
			// while a factory reset was being saved is retired with the rest: a
			// session that connected then could redeem a link the reset retires.
			let mut selected = Vec::new();
			for category in categories {
				selected.extend(
					sources(&shared.borrow(), caller, *category)?
						.into_iter()
						.filter_map(|source| source.retire),
				);
			}
			if matches!(scope, ResetScope::Runtime | ResetScope::All) {
				shared.borrow().journal.borrow_mut().clear();
			}
			let pending: Vec<_> = selected
				.into_iter()
				.map(|act| acts::prepare(&shared, &store, caller, act))
				.collect();
			let mut failed = None;
			for work in pending {
				if let Err(reason) = work.await {
					failed.get_or_insert(reason);
				}
			}
			shared.borrow().changed();
			match failed {
				Some(reason) => Err(reason),
				None => Ok(Argument::Void),
			}
		})
	})
}
