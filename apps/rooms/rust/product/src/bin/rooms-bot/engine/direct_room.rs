//! The bot keeps room in its session's workspace for members who have not
//! written to it before. While the workspace is crowded it leaves one direct
//! conversation at a time: one already closed, else the one heard from longest
//! ago that nothing is using. A member whose conversation was left writes
//! again and opens a new one.
use super::{Backoff, Env};
use crate::bot::rooms::{ConversationId, Crowded, DIRECT_ROOM, Rooms};
use std::{convert::Infallible, time::Duration};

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
		match made(env).await {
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
/// each and at most [`DIRECT_ROOM`] in one look.
async fn made<R: Rooms>(env: &Env<'_, R>) -> Result<(), String> {
	for _ in 0..DIRECT_ROOM {
		let Some(crowded) = env.rooms.crowded_directs().await.map_err(|error| error.to_string())? else {
			return Ok(());
		};
		let Some(conversation) = spare(env, &crowded) else {
			return Ok(());
		};
		// What the bot kept for it goes first. A failure after this leaves a
		// conversation the bot holds nothing for, which the next look leaves.
		env.conversations
			.borrow_mut()
			.let_go(env.store, &mut env.harness_sessions.borrow_mut(), &conversation)
			.map_err(|error| error.to_string())?;
		let operation = crate::bot::identity::new_action(env.store.root()).map_err(|error| error.to_string())?;
		// A workspace that moved on left nothing, and the next look reads it again.
		if env
			.rooms
			.leave_direct(&operation, &conversation, crowded.base)
			.await
			.map_err(|error| error.to_string())?
		{
			env.store.log(&format!(
				"left direct conversation {conversation} to keep room for new ones"
			));
		}
	}
	Ok(())
}

/// The conversation to leave: a closed one, else the open one heard from
/// longest ago. Never one with an open turn, a waiting thread, or triggers
/// the last batch found waiting.
fn spare<R: Rooms>(env: &Env<'_, R>, crowded: &Crowded) -> Option<ConversationId> {
	let mut in_use = env.ledger.borrow().open_conversations();
	in_use.extend(env.threads.borrow().conversations().cloned());
	in_use.extend(env.in_use.borrow().iter().cloned());
	let kept = env.conversations.borrow();
	kept.longest_quiet(crowded.closed.iter(), &in_use)
		.or_else(|| kept.longest_quiet(crowded.open.iter(), &in_use))
		.cloned()
}
