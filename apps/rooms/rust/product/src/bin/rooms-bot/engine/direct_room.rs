//! The bot keeps room in its session's workspace for members who have not
//! written to it before. While the workspace is crowded it leaves one direct
//! conversation at a time: one already closed, else the one heard from longest
//! ago that nothing is using. A member whose conversation was left writes
//! again and opens a new one.
use super::{Backoff, Env};
use crate::bot::rooms::{Base, ConversationId, Crowded, DIRECT_ROOM, Rooms, RoomsError};
use std::{collections::BTreeSet, convert::Infallible, time::Duration};

/// How long the bot waits between looks at how full its workspace is. A look
/// reads the session's workspace once.
const LOOK: Duration = Duration::from_secs(60);

/// Keep room for new direct conversations while the bot serves. It never
/// returns: the serving loop's end drops it.
pub async fn keep_direct_room<R: Rooms>(env: &Env<'_, R>) -> Infallible {
	env.until_linked().await;
	let mut failing = Backoff::standard();
	let mut said: Option<String> = None;
	loop {
		let leaving = made(
			env,
			|| env.rooms.crowded_directs(),
			|operation: String, conversation: ConversationId, base| async move {
				env.rooms.leave_direct(&operation, &conversation, base).await
			},
		);
		match leaving.await {
			Ok(()) => {
				failing.reset();
				said = None;
				tokio::time::sleep(LOOK).await;
			}
			Err(why) => {
				// A failure that comes back unchanged is logged once.
				if said.as_deref() != Some(why.as_str()) {
					env.store
						.log(&format!("could not leave a direct conversation to keep room: {why}"));
					said = Some(why);
				}
				tokio::time::sleep(failing.next()).await;
			}
		}
	}
}

/// Leave direct conversations until the workspace has room, one operation
/// each and at most [`DIRECT_ROOM`] in one look. What the bot kept for a
/// conversation goes only after its leave committed, so a leave that fails
/// costs the conversation nothing. One whose leave failed is passed over
/// for the rest of the look, and the look answers its first failure.
/// `crowded` and `leave` are the session's two answers this reads.
async fn made<R: Rooms>(
	env: &Env<'_, R>,
	crowded: impl AsyncFn() -> Result<Option<Crowded>, RoomsError>,
	leave: impl AsyncFn(String, ConversationId, Base) -> Result<bool, RoomsError>,
) -> Result<(), String> {
	let mut failed = BTreeSet::new();
	let mut first = None;
	for _ in 0..DIRECT_ROOM {
		let Some(crowded) = crowded().await.map_err(|error| error.to_string())? else {
			break;
		};
		let Some(conversation) = spare(env, &crowded, &failed).map_err(|error| error.to_string())? else {
			break;
		};
		let operation = crate::bot::identity::new_action(env.store.root()).map_err(|error| error.to_string())?;
		match leave(operation, conversation.clone(), crowded.base).await {
			Ok(true) => {
				env.conversations
					.borrow_mut()
					.let_go(env.store, &mut env.harness_sessions.borrow_mut(), &conversation)
					.map_err(|error| error.to_string())?;
				env.store.log(&format!(
					"left direct conversation {conversation} to keep room for new ones"
				));
			}
			// The workspace moved on or the leave is still unsettled. The
			// next look reads the workspace again.
			Ok(false) => {
				first.get_or_insert_with(|| format!("leaving {conversation} did not commit"));
				break;
			}
			Err(error) => {
				first.get_or_insert_with(|| error.to_string());
				failed.insert(conversation);
			}
		}
	}
	first.map_or(Ok(()), Err)
}

/// The conversation to leave: a closed one, else the open one heard from
/// longest ago. Never one with an open turn, a waiting thread, triggers the
/// last batch found waiting, a schedule still to run, a background command
/// still to end, or a leave that `failed` in this look. An open
/// conversation the bot has not heard from counts as heard from now: its
/// first line may still be unread, so it is the last one left.
fn spare<R: Rooms>(
	env: &Env<'_, R>,
	crowded: &Crowded,
	failed: &BTreeSet<ConversationId>,
) -> Result<Option<ConversationId>, crate::bot::error::Error> {
	let mut in_use = env.ledger.borrow().open_conversations();
	in_use.extend(env.threads.borrow().conversations().cloned());
	in_use.extend(env.in_use.borrow().iter().cloned());
	let root = env.store.root();
	let scheduled = crate::bot::reminders::waiting_conversations(root)?;
	in_use.extend(scheduled.iter().map(ConversationId::new));
	let commands = crate::bot::background::rows(root)?;
	let running = commands.iter().filter(|row| row.active());
	in_use.extend(running.map(|row| ConversationId::new(row.scope.conversation())));
	let mut kept = env.conversations.borrow_mut();
	let unheard = kept.unheard(crowded.open.iter());
	kept.heard(env.store, &mut env.harness_sessions.borrow_mut(), &in_use, &unheard)?;
	in_use.extend(failed.iter().cloned());
	Ok(kept
		.longest_quiet(crowded.closed.iter(), &in_use)
		.or_else(|| kept.longest_quiet(crowded.open.iter(), &in_use))
		.cloned())
}

#[cfg(test)]
mod tests {
	use super::*;
	use crate::bot::{engine::fixture, rooms::RoomsErrorKind};
	use std::cell::RefCell;

	fn id(name: &str) -> ConversationId {
		ConversationId::new(name)
	}

	/// A workspace whose open direct conversations are `open`, and which has
	/// room once `left` holds `enough` of them.
	async fn look(
		env: &Env<'_, crate::bot::rooms::files::Files>,
		open: &[&str],
		enough: usize,
		answer: impl Fn(&str) -> Result<bool, RoomsError>,
	) -> (Result<(), String>, Vec<String>) {
		let left = RefCell::new(Vec::new());
		let made = made(
			env,
			async || {
				let open: Vec<_> = (open.iter().copied())
					.filter(|name| !left.borrow().iter().any(|gone| gone == name))
					.map(id)
					.collect();
				Ok((left.borrow().len() < enough).then(|| Crowded {
					closed: Vec::new(),
					open,
					base: Base(1),
				}))
			},
			async |_, conversation: ConversationId, _| {
				let answered = answer(conversation.as_str());
				if answered == Ok(true) {
					left.borrow_mut().push(conversation.as_str().to_owned());
				}
				answered
			},
		)
		.await;
		(made, left.into_inner())
	}

	fn hear(env: &Env<'_, crate::bot::rooms::files::Files>, name: &str) {
		let heard = BTreeSet::from([id(name)]);
		env.conversations
			.borrow_mut()
			.heard(
				env.store,
				&mut env.harness_sessions.borrow_mut(),
				&BTreeSet::new(),
				&heard,
			)
			.unwrap();
		env.store.workdir(name).unwrap();
	}

	fn keeps(env: &Env<'_, crate::bot::rooms::files::Files>, name: &str) -> bool {
		env.conversations.borrow().unheard([id(name)].iter()).is_empty()
			&& env.store.root().join("work").join(name).exists()
	}

	#[tokio::test]
	async fn a_leave_that_fails_costs_its_conversation_nothing_and_the_look_goes_on() {
		let parts = fixture::parts("bot-direct-room-failed-leave");
		crate::bot::identity::seed(&parts.store).unwrap();
		let env = parts.env();
		for name in ["old", "mid"] {
			hear(&env, name);
		}
		let refused = |name: &str| match name {
			"old" => Err(RoomsError::new(RoomsErrorKind::Refused, "not this one")),
			_ => Ok(true),
		};
		let (made, left) = look(&env, &["old", "mid"], 1, refused).await;
		assert_eq!(made, Err("not this one".into()));
		assert_eq!(left, ["mid"]);
		assert!(keeps(&env, "old"), "a refused leave forgot its conversation");
		assert!(!keeps(&env, "mid"));
		// A leave that did not commit ends the look and forgets nothing.
		hear(&env, "mid");
		let (made, left) = look(&env, &["old", "mid"], 1, |_| Ok(false)).await;
		assert!(made.unwrap_err().contains("did not commit"));
		assert!(left.is_empty() && keeps(&env, "old") && keeps(&env, "mid"));
	}

	#[tokio::test]
	async fn a_conversation_not_heard_from_yet_is_the_last_one_left() {
		let parts = fixture::parts("bot-direct-room-unheard");
		crate::bot::identity::seed(&parts.store).unwrap();
		let env = parts.env();
		for name in ["old", "mid"] {
			hear(&env, name);
		}
		let (made, left) = look(&env, &["new", "old", "mid"], 3, |_| Ok(true)).await;
		assert_eq!(made, Ok(()));
		assert_eq!(left, ["old", "mid", "new"]);
	}

	#[tokio::test]
	async fn a_conversation_with_a_schedule_still_to_run_is_not_left() {
		use crate::bot::reminders::{self, Kind, Request, When};
		let parts = fixture::parts("bot-direct-room-scheduled");
		crate::bot::identity::seed(&parts.store).unwrap();
		let env = parts.env();
		for name in ["old", "mid"] {
			hear(&env, name);
		}
		let scope = serde_json::from_value(serde_json::json!({
			"kind": "direct", "conversation": "old", "grant": "a".repeat(64), "target": "b".repeat(64)
		}))
		.unwrap();
		let order = Request {
			kind: Kind::Reminder,
			id: "check",
			when: When::parse(Some("20m"), None).unwrap(),
			repeat: None,
			text: "Check the build.",
		};
		reminders::create(env.store.root(), scope, order, reminders::now(), || Ok(())).unwrap();
		let (made, left) = look(&env, &["old", "mid"], 2, |_| Ok(true)).await;
		assert_eq!(made, Ok(()));
		assert_eq!(left, ["mid"]);
	}
}
