//! The bot says it is a bot in every room its session holds, so each room's
//! member list names it as one from its first look. Once the link answers,
//! the bot tells every room where its member names no kind. Room activity
//! wakes the scan, and a periodic look covers gaps in activity.
//! A kind the session's owner chose for a room stands.
use super::{Backoff, Env};
use crate::bot::rooms::Rooms;
use rooms_application::content::session::workspace::MAX_CONVERSATIONS;
use std::{convert::Infallible, time::Duration};

/// How long the bot waits between looks for a room where its member names no
/// kind. A look that finds none reads the session's workspace once.
const LOOK: Duration = Duration::from_secs(15);

/// Keep every room saying what this member is while the bot serves. It never
/// returns: the serving loop's end drops it.
pub async fn declare<R: Rooms>(env: &Env<'_, R>) -> Infallible {
	env.until_linked().await;
	let mut failing = Backoff::standard();
	let mut said: Option<String> = None;
	loop {
		match told(env).await {
			Ok(()) => {
				failing.reset();
				said = None;
				tokio::select! {
					() = tokio::time::sleep(LOOK) => {},
					() = env.rooms.room_needs_kind() => {},
				}
			}
			Err(why) => {
				// A failure that comes back unchanged is logged once.
				if said.as_deref() != Some(why.as_str()) {
					env.store
						.log(&format!("could not say in a room that this member is a bot: {why}"));
					said = Some(why);
				}
				tokio::time::sleep(failing.next()).await;
			}
		}
	}
}

/// Tell each room where the member names no kind, one operation each. A
/// session holds at most [`MAX_CONVERSATIONS`] rooms, so the looks are bounded
/// by that many however often the session moves on under one.
async fn told<R: Rooms>(env: &Env<'_, R>) -> Result<(), String> {
	for _ in 0..MAX_CONVERSATIONS {
		let Some((room, base)) = env.rooms.undeclared_room().await.map_err(|error| error.to_string())? else {
			return Ok(());
		};
		let operation = crate::bot::identity::new_action(env.store.root()).map_err(|error| error.to_string())?;
		env.rooms
			.declare_bot(&operation, &room, base)
			.await
			.map_err(|error| error.to_string())?;
	}
	Ok(())
}
