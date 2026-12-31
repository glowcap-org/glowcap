//! Retiring the rows an operator chose, a batch at a time.
use super::{
	super::document::Store, Category, ForgetAsk, RetireError, Shared, Value, acts, batch, faces, forgettable, history,
	link_as_shown, prepare_forget, reference_acts, verbs,
};
use crate::server::authority::{
	self,
	forget::{ROOM_REMOVED, retire_forgotten},
};
use glowcap::Argument;
use rooms_application::{
	failure::{Failure, FailureCode},
	server::operations::operator::{Chosen, inventory::Act, read_chosen},
};
use std::{
	cell::Cell,
	collections::{HashMap, HashSet},
	ops::ControlFlow,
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
			let mut receipt = Receipt::of(chosen.len());
			for row in chosen {
				let answer = act(&shared, &store, caller, row, &mut references).await;
				if receipt.count(answer).is_break() {
					break;
				}
			}
			Ok(Argument::List(vec![
				Argument::Integer(receipt.retired),
				Argument::Integer(receipt.left),
				receipt.refused.into(),
			]))
		})
	})
}

/// What a batch came to: how many rows went, how many it did not get through,
/// and why the first one stayed, or why the batch stopped.
struct Receipt {
	retired: i64,
	left: i64,
	refused: String,
}

impl Receipt {
	fn of(rows: usize) -> Self {
		Self {
			retired: 0,
			left: rows as i64,
			refused: String::new(),
		}
	}

	/// Count one row's answer, and say whether the rows after it still go.
	fn count(&mut self, answer: Result<(), RetireError>) -> ControlFlow<()> {
		match answer {
			Err(RetireError::Refused(reason)) if !gone(&reason) => {
				if self.refused.is_empty() {
					self.refused = reason;
				}
			}
			Err(RetireError::Failed(reason)) => {
				self.refused = reason;
				return ControlFlow::Break(());
			}
			Err(RetireError::Unfinished(reason)) => {
				self.retired += 1;
				self.left -= 1;
				self.refused = reason;
				return ControlFlow::Break(());
			}
			Ok(()) | Err(RetireError::Refused(_)) => self.retired += 1,
		}
		self.left -= 1;
		ControlFlow::Continue(())
	}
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
		let retire = retire_forgotten(name, ROOM_REMOVED);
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

#[cfg(test)]
mod tests {
	use super::*;

	/// The directory's half of `test/rooms/chosen_rows_laws`.
	#[test]
	fn a_receipt_counts_each_row_once_and_stops_where_the_directory_could_not_go_on() {
		let kept = |why: &str| Err(RetireError::Refused(why.into()));
		let already = FailureCode::AlreadyGone.line("it went");
		for (last, expected) in [
			(Ok(()), (3, 0, "first")),
			(Err(RetireError::Failed("full".into())), (2, 2, "full")),
			(Err(RetireError::Unfinished("restart".into())), (3, 1, "restart")),
		] {
			let stops = last.is_err();
			let mut rows = vec![Ok(()), kept("first"), kept("second"), kept(&already), last];
			if stops {
				rows.push(Ok(()));
			}
			let mut receipt = Receipt::of(rows.len());
			let stopped = rows.into_iter().any(|row| receipt.count(row).is_break());
			assert_eq!(stopped, stops);
			assert_eq!((receipt.retired, receipt.left, receipt.refused.as_str()), expected);
		}
	}
}
