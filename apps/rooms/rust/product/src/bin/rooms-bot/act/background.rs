//! A turn starts a command that outlives it, reads what the command printed,
//! and stops it. The serving bot runs the command, so the verb only writes
//! what it asks and reads what the bot recorded.
use super::{Turn, Verb, held, required, with_view};
use crate::{
	background::{self, Asking},
	config::Config,
	error::Error,
	harness::Permission,
	request::Request,
	stamp,
};
use serde_json::{Value, json};
use std::time::Duration;

/// How long `background` waits for the serving bot to start the command, so
/// its answer says whether the command runs: the bot's look at its table, the
/// hosting of the command's terminal, and its line when the terminal cannot
/// open under the turn.
const STARTS_WITHIN: Duration = Duration::from_secs(15);
const LOOK_EVERY: Duration = Duration::from_millis(200);

/// Whether a bot with `permission` may start background commands. The tool
/// list and the refusal in [`run`] both ask this one question.
pub(super) fn offered(permission: Permission) -> bool {
	permission == Permission::Full
}

pub(super) async fn run(request: &Request, verb: Verb, turn: &Turn) -> Result<Value, Error> {
	turn.begin()?;
	if verb == Verb::Background {
		let config = Config::configured(&turn.bot)?
			.ok_or_else(|| Error::Config("the bot has no stored harness settings".into()))?;
		if !offered(config.permission) {
			return Err(Error::Usage(
				"this bot starts no background command, because its operator has not given it full permission".into(),
			));
		}
	}
	with_view(turn, |live| async move {
		let scope = held(&live, &turn.conversation, &turn.budget).await?;
		turn.require_running()?;
		let report = match verb {
			Verb::Background => {
				let id = required(request, "id")?;
				let directory = turn.base_directory()?;
				let asking = Asking {
					turn: turn.id,
					id,
					command: required(request, "command")?,
					directory: &directory,
				};
				let mut report = background::ask(&turn.bot, scope.clone(), asking, stamp::seconds(), || turn.spend())?;
				let until = tokio::time::Instant::now() + STARTS_WITHIN;
				while report["state"] == "starting" && tokio::time::Instant::now() < until {
					tokio::time::sleep(LOOK_EVERY).await;
					report = background::show(&turn.bot, &scope, id)?;
				}
				report
			}
			Verb::StopBackground => background::stop(&turn.bot, &scope, required(request, "id")?, stamp::seconds())?,
			_ => match request.single("id")? {
				Some(id) => background::show(&turn.bot, &scope, id)?,
				None => return Ok(json!({"ok": true, "backgrounds": background::list(&turn.bot, &scope)?})),
			},
		};
		Ok(json!({"ok": true, "background": report}))
	})
	.await
}
