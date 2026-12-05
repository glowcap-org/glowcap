//! The operator's reference (ADR-0078): one live object of kind `bot` that
//! lists each turn the bot has open by its transcript. It has one share, at
//! full detail with operate, so whoever holds its link reaches every control
//! of every open turn, and through a turn its thread. The bot writes
//! that link to `operator.link` in its directory for its operator, and
//! nothing prints it.
//!
//! The share is named by a secret the bot keeps in `operator.secret`, so the
//! session keeps one link for the bot across its restarts and reconnects.
//! Deleting the secret gives a new link the next time the bot shares the
//! object, and the old link then reaches nothing.
//!
//! The object lasts as the connection that hosts it does. A turn whose
//! transcript a newer connection hosts opens the object again there, under
//! the same link. A call the session fails withdraws the object, and the next
//! turn opens it again. A turn the object does not list goes on, and an
//! approval it asks for is declined at once, because no reader holds operate
//! over it.
use super::{Env, deliver::within, feed::HOSTING_DEADLINE};
use crate::bot::{
	ledger::TurnId,
	record::OPERATE,
	rooms::{Handle, Rooms, Share, ShareName},
	store::Store,
};
use rooms_application::{
	agents::bot::{Bot, Change, Status},
	live::{Controls, Detail, Held, Linked, Live, transcript},
	word::Word,
};
use rooms_platform::{entropy, storage};
use std::collections::BTreeMap;
use tokio::sync::Mutex;

/// The file that holds the secret naming the operator's share.
pub const SECRET: &str = "operator.secret";
/// The file the operator reads the reference's link from.
pub const LINK: &str = "operator.link";

/// The object as one connection hosts it.
struct Shown {
	handle: Handle,
	/// The object's state with every change sent to the host.
	bot: Bot,
	/// The number each listed turn's transcript goes by.
	turns: BTreeMap<TurnId, Held>,
	/// The number the next turn goes by, or none once every number is taken.
	next: Option<Held>,
}

/// The operator's reference, once a turn has opened it. One call at a time
/// changes it, so two turns opening together open one object.
#[derive(Default)]
pub struct Operator {
	shown: Mutex<Option<Shown>>,
}

/// List turn `id`, whose transcript is hosted as `transcript`, so the
/// operator reaches it at operate. Answers whether the turn is listed.
pub async fn list<R: Rooms>(env: &Env<'_, R>, id: TurnId, transcript: Handle) -> bool {
	let mut shown = env.operator.shown.lock().await;
	if shown
		.as_ref()
		.is_none_or(|one| one.handle.connection != transcript.connection)
	{
		// An object an older connection hosted ended with it.
		*shown = None;
		match open(env).await {
			Ok(opened) => *shown = Some(opened),
			Err(cause) => {
				env.store.log(&format!(
					"turn {}: the operator's reference does not open: {cause}",
					id.0
				));
				return false;
			}
		}
	}
	let Some(one) = shown.as_mut() else {
		return false;
	};
	let (Some(number), Some(kind)) = (one.next, Word::new(transcript::KIND)) else {
		return false;
	};
	let change = Change::Turn(Linked {
		kind,
		reference: number,
	});
	if let Err(refusal) = one.bot.fit(&change) {
		env.store.log(&format!(
			"turn {}: the operator's reference cannot list it: {refusal}",
			id.0
		));
		return false;
	}
	one.next = number.0.checked_add(1).map(Held);
	let handle = one.handle;
	let listed = match within(HOSTING_DEADLINE, env.rooms.link(handle, number, transcript)).await {
		Ok(()) => within(HOSTING_DEADLINE, env.rooms.change::<Bot>(handle, &change)).await,
		Err(error) => Err(error),
	};
	if let Err(error) = listed {
		*shown = None;
		env.store.log(&format!(
			"turn {}: the operator's reference stops at a call the session failed: {}",
			id.0, error.message
		));
		return withdraw(env, handle).await;
	}
	// tolerant: `fit` took the change above, so applying it cannot fail.
	let _ = one.bot.apply(change);
	one.turns.insert(id, number);
	true
}

/// Take turn `id` off the list once its transcript closes.
pub async fn done<R: Rooms>(env: &Env<'_, R>, id: TurnId) {
	let mut shown = env.operator.shown.lock().await;
	let Some(one) = shown.as_mut() else {
		return;
	};
	let Some(number) = one.turns.remove(&id) else {
		return;
	};
	let change = Change::Done(number);
	let handle = one.handle;
	if let Err(error) = within(HOSTING_DEADLINE, env.rooms.change::<Bot>(handle, &change)).await {
		*shown = None;
		env.store.log(&format!(
			"turn {}: the operator's reference stops at a call the session failed: {}",
			id.0, error.message
		));
		withdraw(env, handle).await;
		return;
	}
	if let Err(refusal) = one.bot.apply(change) {
		// tolerant: the host took the same change, and this copy only
		// answers what the next change may be.
		env.store.log(&format!(
			"the operator's reference lists a turn it cannot drop: {refusal}"
		));
	}
}

/// Close the reference and withdraw it as the bot stops serving.
pub async fn close<R: Rooms>(env: &Env<'_, R>) {
	let Some(one) = env.operator.shown.lock().await.take() else {
		return;
	};
	let closed = Change::End(Status::Closed);
	if let Err(error) = within(HOSTING_DEADLINE, env.rooms.change::<Bot>(one.handle, &closed)).await {
		// tolerant: withdrawing the object next ends it for every reader.
		env.store
			.log(&format!("the operator's reference could not close: {}", error.message));
	}
	withdraw(env, one.handle).await;
}

/// Open the object, share it under the bot's secret, and write the link for
/// the operator. A failure after the open withdraws the object.
async fn open<R: Rooms>(env: &Env<'_, R>) -> Result<Shown, String> {
	let secret = secret(env.store)?;
	let bot = named(env)?;
	let share = share().ok_or("the share's controls were refused")?;
	let handle = within(HOSTING_DEADLINE, env.rooms.open(&bot, None))
		.await
		.map_err(|error| error.message)?;
	let written = match within(HOSTING_DEADLINE, env.rooms.share::<Bot>(handle, &share, Some(&secret))).await {
		Ok(shared) => {
			let link = shared.link;
			env.private_links.borrow_mut().insert(link.link().to_owned());
			env.store
				.write_bytes(LINK, format!("{}\n", link.link()).as_bytes())
				.map_err(|error| error.to_string())
		}
		Err(error) => Err(error.message),
	};
	if let Err(cause) = written {
		withdraw(env, handle).await;
		return Err(cause);
	}
	Ok(Shown {
		handle,
		bot,
		turns: BTreeMap::new(),
		next: Some(Held(1)),
	})
}

/// The bot as its operator knows it: by its directory's name, or by its
/// harness when that name is not one line of plain text.
fn named<R: Rooms>(env: &Env<'_, R>) -> Result<Bot, String> {
	let directory = env.store.root().file_name().and_then(|name| name.to_str());
	directory.and_then(|name| Bot::new(name.to_owned()).ok()).map_or_else(
		|| Bot::new(env.harness.name().to_owned()).map_err(|refusal| refusal.to_string()),
		Ok,
	)
}

/// The reference's one share: every step of each turn, and the word every
/// control is marked with.
fn share() -> Option<Share> {
	Some(Share {
		detail: Detail::Full,
		controls: Controls::new([Word::new(OPERATE)?])?,
	})
}

/// The secret that names the reference's share, made the first time.
fn secret(store: &Store) -> Result<ShareName, String> {
	let mut secret = ShareName::default();
	match storage::read(&store.root().join(SECRET), secret.len() + 1) {
		Ok(Some(bytes)) => {
			return bytes.try_into().map_err(|_| {
				format!("{SECRET} holds no secret this bot made. Delete it, and the bot makes a new one and a new link")
			});
		}
		Ok(None) => {}
		Err(error) => return Err(format!("reading {SECRET}: {error}")),
	}
	entropy::fill(&mut secret).map_err(|error| error.to_string())?;
	store.write_bytes(SECRET, &secret).map_err(|error| error.to_string())?;
	Ok(secret)
}

/// Withdraw the object hosted as `handle`, which lists no turn the bot keeps.
/// Answers false, as a turn the withdrawn object listed is not reached.
async fn withdraw<R: Rooms>(env: &Env<'_, R>, handle: Handle) -> bool {
	if let Err(error) = within(HOSTING_DEADLINE, env.rooms.withdraw(handle)).await {
		// tolerant: the object ends as lost with its connection, and the
		// next turn opens another under the same link.
		env.store.log(&format!(
			"the operator's reference could not be withdrawn: {}",
			error.message
		));
	}
	false
}
