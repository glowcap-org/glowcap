//! Opening a turn's feed: the record hosted, the agent line that links it
//! posted and settled, and the share that line gives. A failed host leaves
//! the turn with an ordinary reply. A committed line stays with delivery.
use super::{Asker, Feed, HOSTING_DEADLINE, Inner, Lifecycle, OPENING_BOUND, Slot, answers::Answers};
use crate::bot::{
	classify::Trigger,
	config::Config,
	engine::{
		Env,
		deliver::{Settling, settle_agent_line, within},
		operator,
		shown_threads::turn_link,
	},
	error::Error,
	fault::{self, Fail},
	ledger::{Asked, TurnId},
	record::{Places, Record},
	rooms::{Handle, Kind, LineLink, LineLinks, Place, Rooms, Share, Spot},
	store, thread_words,
};
use rooms_application::{live::Controls, room::line_ref::LineRef};
use rooms_platform::storage::StorageError;
use std::{
	cell::{Cell, RefCell},
	collections::VecDeque,
	rc::Rc,
};
use tokio::{
	sync::{Notify, watch},
	time::Instant,
};

/// Open the feed of turn `id` once, before its first run: host its record,
/// post the agent line that links it, and give the line a moment to settle
/// while the operator's reference lists the turn.
/// Only a turn a person began by a line has one. A turn
/// that already has an agent line has hosted its transcript in a run of this
/// process or an earlier one, so nothing is hosted again. A failure here is
/// logged with its cause and the turn runs as an ordinary one.
pub async fn open<R: Rooms>(
	env: &Env<'_, R>,
	id: TurnId,
	asked: &Asked,
	reply_ends: Instant,
	stop: &mut tokio::sync::watch::Receiver<bool>,
) {
	if env.feeds.borrow().contains_key(&id) {
		return;
	}
	let ledger_has_line = env.ledger.borrow().agent_line(id).is_some();
	let scheduled = env.ledger.borrow().scheduled(id).is_some();
	if scheduled || ledger_has_line {
		env.feeds.borrow_mut().insert(id, Slot::Without);
		return;
	}
	// Shared turns spend at most a quarter of their remaining reply time
	// preparing the optional record, even when the provider is idle.
	let preparation = env.config.shared_session().then(|| {
		let now = Instant::now();
		now + (reply_ends.saturating_duration_since(now) / 4).min(HOSTING_DEADLINE)
	});
	let feed = match begin(env, (id, asked), preparation).await {
		Ok(feed) => Rc::new(feed),
		Err(cause) => {
			env.store.log(&format!(
				"turn {}: the turn shows no transcript, and goes on: {cause}",
				id.0
			));
			env.feeds.borrow_mut().insert(id, Slot::Without);
			return;
		}
	};
	// The feed is in place before the line can post, so an act on the line
	// finds it.
	env.feeds.borrow_mut().insert(id, Slot::Feed(feed.clone()));
	let remaining = preparation.map_or(OPENING_BOUND, |until| until.saturating_duration_since(Instant::now()));
	let settle = async {
		if remaining.is_zero() {
			Ok(Settling::Pending)
		} else {
			settle_agent_line(env, id, stop, Some(remaining)).await
		}
	};
	let settled = if env.config.shared_session() {
		env.operator.changed();
		settle.await
	} else {
		let (listed, settled) = tokio::join!(operator::list(env, id, &feed), settle);
		if !listed {
			feed.listing_failed();
		}
		settled
	};
	if let Err(error) = settled {
		// tolerant: the line settles in delivery, and a storage failure here
		// meets the turn's own writes next.
		env.store
			.log(&format!("turn {}: settling the agent line: {error}", id.0));
	}
}

/// Host the record and post the line linking it, and give the feed. The
/// failure is the cause to log.
async fn begin<R: Rooms>(
	env: &Env<'_, R>,
	(id, asked): (TurnId, &Asked),
	preparation: Option<Instant>,
) -> Result<Feed, String> {
	let words: Vec<_> = asked.triggers.iter().map(Trigger::shown).collect();
	let stem = store::data_stem(&asked.conversation, env.ledger.borrow().scope(id));
	let managed = store::work_dir(env.store.root(), &stem);
	let workdir = env.config.agent_directory(env.store.root(), &managed);
	let places = Places {
		inbox: (workdir.as_ref() != managed).then(|| crate::bot::inbox::path(&managed)),
		workdir: workdir.into_owned(),
		home: crate::bot::home::path(env.store.root()),
	};
	let producer = env.harness.name();
	// A turn's lines each open an entry of their own, so each is drawn by the
	// member who said it.
	let mut asks: Vec<(&str, Option<LineRef>)> = asked
		.triggers
		.iter()
		.zip(&words)
		.map(|(trigger, words)| (words.as_ref(), trigger.said.clone()))
		.collect();
	let first = if asks.is_empty() { ("", None) } else { asks.remove(0) };
	let mut room_askers = Vec::new();
	for author in asked.triggers.iter().filter_map(|trigger| trigger.asker().author) {
		if !room_askers.contains(&author) {
			room_askers.push(author);
		}
	}
	let question_askers =
		(!asked.triggers.is_empty() && asked.kind == crate::bot::rooms::Kind::Direct) || !room_askers.is_empty();
	let mut record = Record::new(
		&Record::titled(&Trigger::subject(&asked.triggers)),
		producer,
		first,
		places,
		room_askers,
	)
	.map_err(|refusal| format!("the record was refused: {refusal:?}"))?;
	for (text, line) in asks {
		record.asked(text, line, 0);
	}
	// The host opens from the whole state, which already holds the asking, so
	// the changes that made it are not sent again.
	drop(record.take());
	let share = shown(env.config);
	// Local work that can fail comes first, so a failure leaves nothing hosted.
	let operation = crate::bot::identity::new_action(env.store.root()).map_err(|error| error.to_string())?;
	let hosted = match preparation {
		Some(until) if Instant::now() >= until => return Err("the transcript preparation budget elapsed".into()),
		Some(until) => turn_link::host_transcript(env, record.transcript(), &share, until).await,
		None => within(HOSTING_DEADLINE, env.rooms.host(record.transcript(), &share)).await,
	}
	.map_err(|error| error.message)?;
	post(env, (id, asked), operation, hosted.handle, hosted.link.clone()).await?;
	let feed = Feed {
		inner: RefCell::new(Inner {
			record,
			state: Lifecycle::Feeding { end: None },
			queue: VecDeque::new(),
			opened: Vec::new(),
		}),
		handle: hosted.handle,
		link: hosted.link,
		conversation: asked.conversation.clone(),
		kind: asked.kind,
		askers: asked
			.triggers
			.iter()
			.map(|trigger| Asker {
				scope: trigger.scope.clone(),
				from: if asked.kind == crate::bot::rooms::Kind::Direct {
					trigger.from.clone()
				} else {
					None
				},
				author: trigger.asker().author,
			})
			.collect(),
		id,
		bound: RefCell::default(),
		log: env.store.logger(),
		began: Instant::now(),
		news: Notify::new(),
		over: Cell::new(false),
		called_off: watch::Sender::new(false),
		// The askers answer a question by an act of their own, and the
		// operator answers anything through its reference once it lists the
		// turn.
		answers: Answers::new(question_askers),
		direct: RefCell::new(super::direct::State::from_asked(asked)),
		thread_write: Default::default(),
		publication: Default::default(),
	};
	Ok(feed)
}

/// Keep the agent line linking the record hosted as `handle` in the ledger
/// for delivery to post. A failure withdraws the record and is the cause to
/// log.
async fn post<R: Rooms>(
	env: &Env<'_, R>,
	(id, asked): (TurnId, &Asked),
	operation: String,
	handle: Handle,
	link: LineLink,
) -> Result<(), String> {
	let links = match LineLinks::new([link]) {
		Ok(links) => links,
		Err(invalid) => {
			withdraw(env, id, handle).await;
			return Err(invalid.to_string());
		}
	};
	let written = if fault::fails(Fail::AgentLineWrite) {
		Err(Error::Storage(StorageError::Io(std::io::Error::from_raw_os_error(5))))
	} else {
		agent_place(env, asked).and_then(|place| {
			env.ledger
				.borrow_mut()
				.begin_agent_line(env.store, id, operation, links, place)
		})
	};
	if let Err(error) = written {
		withdraw(env, id, handle).await;
		return Err(error.to_string());
	}
	Ok(())
}

/// Where the turn's agent line belongs. A turn asked from the bot's thread
/// answers in it. In a room, an agent line that answers the main stream opens
/// the conversation's thread under the word the bot keeps for it, minted with
/// the first such line. The room takes an opener of a thread it holds and
/// keeps it open, and an opener of one it let go opens it again, so the thread
/// the session names is open after each answer in the main stream. A direct
/// conversation is its own thread.
fn agent_place<R: Rooms>(env: &Env<'_, R>, asked: &Asked) -> Result<Spot, Error> {
	if asked.kind != Kind::Room {
		return Ok(Spot::default());
	}
	if let Some(trigger) = asked.triggers.first().filter(|trigger| !trigger.thread.is_main()) {
		return Ok(trigger.thread);
	}
	let word = env
		.thread_words()
		.keep(env.store, &asked.conversation, thread_words::mint)?;
	Ok(Spot(Place::Opens(word)))
}

/// The share every link the bot posts gives: the work at the operator's
/// watch detail, and no control. A reader stops the turn, answers it, or
/// changes a setting by an act in the conversation, which names its sender.
pub(in crate::bot::engine) fn shown(config: &Config) -> Share {
	Share {
		detail: config.watch_detail,
		controls: Controls::none(),
	}
}

/// Withdraw a transcript whose agent line could not be recorded.
async fn withdraw<R: Rooms>(env: &Env<'_, R>, id: TurnId, handle: Handle) {
	if env.config.shared_session() {
		turn_link::withdraw_unlinked(&env.shown_threads, handle);
		return;
	}
	if let Err(error) = within(HOSTING_DEADLINE, env.rooms.withdraw(handle)).await {
		// tolerant: the object lasts only as the connection does, and nothing
		// links it.
		env.store.log(&format!(
			"turn {}: withdrawing the transcript no line links: {}",
			id.0, error.message
		));
	}
}
