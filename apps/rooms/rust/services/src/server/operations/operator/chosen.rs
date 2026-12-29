//! Retiring the rows an operator chose, a batch at a time.
use super::{
	super::document::Store, Category, ForgetAsk, RetireError, Shared, Value, acts, batch, faces, forgettable, history,
	link_as_shown, prepare_forget, reference_acts, retire_forgotten, verbs,
};
use crate::server::authority;
use glowcap::Argument;
use rooms_application::{
	failure::{Failure, FailureCode},
	server::operations::operator::{Chosen, inventory::Act, read_chosen},
};
use std::{
	cell::Cell,
	collections::{HashMap, HashSet},
	rc::Rc,
};

/// Answer how many rows went, how many were not tried, and why the first one
/// stayed. A row that went before its act counts as gone, since that is what
/// was asked for.
pub(super) fn retire(shared: &Shared, caller: u64, values: &[Value<'_>]) -> Result<Argument, String> {
	let (category, chosen) = read_chosen(values)?;
	let state = shared.borrow();
	let shared = shared.clone();
	state.operations.later(&state, verbs::RETIRE_CHOSEN, move |store| {
		Box::pin(async move {
			let _notices = batch::Notices::hold(&shared);
			let mut references = match category {
				Category::References => {
					let ids: HashSet<_> = chosen
						.iter()
						.filter_map(|row| match row {
							Chosen::Reference(id) => Some(id.as_str()),
							_ => None,
						})
						.collect();
					reference_acts(&shared.borrow(), caller, |id| ids.contains(id))?.collect()
				}
				_ => HashMap::new(),
			};
			let (mut retired, mut left) = (0, chosen.len() as i64);
			let mut refused = String::new();
			for row in chosen {
				match act(&shared, &store, caller, row, &mut references).await {
					Ok(()) => retired += 1,
					Err(RetireError::Refused(reason)) if gone(&reason) => retired += 1,
					Err(RetireError::Refused(reason)) if refused.is_empty() => refused = reason,
					Err(RetireError::Refused(_)) => {}
					Err(RetireError::Failed(reason)) => {
						refused = reason;
						break;
					}
					Err(RetireError::Unfinished(reason)) => {
						retired += 1;
						left -= 1;
						refused = reason;
						break;
					}
				}
				left -= 1;
			}
			Ok(Argument::List(vec![
				Argument::Integer(retired),
				Argument::Integer(left),
				refused.into(),
			]))
		})
	})
}

fn gone(reason: &str) -> bool {
	Failure::parse(reason).is_some_and(|failure| {
		matches!(
			failure.code,
			FailureCode::AlreadyGone | FailureCode::NoSuchRoom | FailureCode::RoomRetired
		)
	})
}

async fn act(
	shared: &Shared,
	store: &Store,
	caller: u64,
	row: Chosen,
	references: &mut HashMap<String, Option<Act>>,
) -> Result<(), RetireError> {
	let pending = match row {
		Chosen::Forget(ask) => return forget(shared, ask).await,
		Chosen::Link { name, version } => {
			link_as_shown(&shared.borrow(), &name, &version).map_err(RetireError::Refused)?;
			let revoked = acts::prepare(shared, store, caller, Act::RevokeRoomLink(name.clone())).await;
			// Somebody else can revoke this link while its turn comes up.
			return revoked.or_else(|reason| {
				let authority = &shared.borrow().authority;
				if authority.room_link_active(&name) && faces::link_version(authority, &name) == version {
					Err(RetireError::Failed(reason))
				} else {
					Ok(())
				}
			});
		}
		Chosen::Registration { nick, session } => {
			return acts::revoke_nick(&mut shared.borrow_mut(), caller, &nick, &session).map_err(RetireError::Refused);
		}
		Chosen::Session(id) => acts::prepare(shared, store, caller, Act::Disconnect(id)),
		Chosen::Room { id, only_empty } => return batch::removing(shared, store, caller, id, only_empty).await,
		Chosen::Reference(id) => match references.remove(&id) {
			Some(Some(act)) => acts::prepare(shared, store, caller, act),
			Some(None) => return Err(RetireError::Refused("that nickname is this operator's own".into())),
			None => return Ok(()),
		},
	};
	pending.await.map_err(RetireError::Refused)
}

/// Forget one room, saved before it is gone. What its record or its members
/// refuse is about this room. Anything after that is about the save.
async fn forget(shared: &Shared, ask: ForgetAsk) -> Result<(), RetireError> {
	#[derive(Clone, Copy)]
	enum Stage {
		Refused,
		Saving,
		Committed,
	}
	let stage = Rc::new(Cell::new(Stage::Saving));
	let saved = {
		let state = shared.borrow();
		let ask = forgettable(&state, ask).map_err(RetireError::Refused)?;
		let reserved = history::reserve_worker(&state).map_err(RetireError::Failed)?;
		let name = ask.name.clone();
		let prepare = prepare_forget(ask);
		let retire = retire_forgotten(name);
		let checking = stage.clone();
		let committing = stage.clone();
		authority::queue::request_forget(
			&state,
			verbs::RETIRE_CHOSEN,
			reserved,
			move |state| prepare(state).inspect_err(|_| checking.set(Stage::Refused)),
			move |state, key| {
				committing.set(Stage::Committed);
				retire(state, key);
			},
		)
	};
	saved.await.map(|_| ()).map_err(|reason| match stage.get() {
		Stage::Refused => RetireError::Refused(reason),
		Stage::Saving => RetireError::Failed(reason),
		Stage::Committed => RetireError::Unfinished(reason),
	})
}
