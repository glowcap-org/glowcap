//! The live object each conversation's agent session is shown as, so a
//! reader sees the agent's settings, the commands it offers, and how much of
//! its context it uses. The bot opens the object when the session's first
//! process starts, and names the room thread word it answers in. Each turn
//! links it from the turn's transcript, and the object lists the turn back. A
//! reader reaches it through that turn's share, and only the operator's
//! share shows its control. A member changes a setting by a `set` act, which
//! `engine/acts.rs` comes to as a call of that control.
//!
//! The object outlives the turns and the process: a process the bot closes
//! on its idle bound leaves the session standing, and the next turn's process
//! reports into the same object, and so does the process a change of
//! settings starts. The object closes, then is withdrawn, only
//! when the bot forgets the session or stops. When the bot stops, every
//! process ends first, so every object ends before the bot does.
//!
//! What the harness reports goes out as it changes, one replacement for each
//! part that changed, so a report the host has not yet taken is replaced by
//! the next. A report the kind refuses, such as a list past its bounds,
//! leaves that part as the object holds it. A call the session fails stops
//! showing the thread, and the thread goes on unshown.
use super::{
	Env,
	deliver::within,
	feed::HOSTING_DEADLINE,
	reopen::{REOPEN_WAIT, Reopened, park, reopen},
};
use crate::bot::{
	record::OPERATE,
	rooms::{Called, ConversationId, Handle, Kind, LineLink, Rooms, Scope},
	runner::thread::{Reported, Unset, Watch},
};
use futures_util::{StreamExt, stream::FuturesUnordered};
use rooms_application::{
	agents::thread::{self, Change, Set, Status, Thread},
	live::{Control, Held, Linked, Live, transcript},
	room::{line_ref::LineRef, threads::PublicationKey},
	word::Word,
};
use std::cell::RefCell;
mod direct;
pub(super) use direct::publish_direct;
use direct::withdraw_direct;
use tokio::{
	sync::{Notify, watch},
	time::timeout,
};

/// The number the thread's one control goes by.
const SET: Held = Held(1);
/// The number the thread's first turn goes by. Each later turn takes the next.
const FIRST_TURN: Held = Held(2);
/// Refuses a setting the agent does not offer, or a value the setting does
/// not take.
const NOT_OFFERED: &str = "The agent does not offer that setting.";
/// Refuses a change to a session the bot could not start again.
const NOT_RESUMED: &str = "The agent could not start again. Send it a message.";
/// Refuses a change the agent's session cannot take now: it is not open,
/// or it still waits on earlier changes.
const NOT_NOW: &str = "The agent cannot take a change now. Try again.";
/// Refuses a change the agent refused.
const REFUSED: &str = "The agent refused the change.";
/// A change without an answer may have taken effect.
const UNANSWERED: &str = "The agent did not confirm whether the setting changed.";

/// Where a thread's turns run: its conversation and its kind.
#[derive(Clone)]
pub struct Origin {
	pub conversation: ConversationId,
	pub kind: Kind,
	pub direct_scope: Option<Scope>,
}

/// One thread shown as an object.
struct One {
	handle: Handle,
	/// The conversation's record stem, which names its session however many
	/// processes it runs in.
	stem: String,
	/// The object's state with every change sent to the host. A change the
	/// host fails withdraws the object, so the two differ only while a change
	/// is on its way.
	thread: Thread,
	watch: Watch,
	publication: Option<(PublicationKey, LineLink)>,
	direct_watch: Option<LineLink>,
	direct_published: bool,
	origin: Origin,
	/// The number the next turn goes by, or none once every number is taken.
	next_turn: Option<Held>,
}

/// The threads shown as objects, and the reports of those not yet followed.
#[derive(Default)]
pub struct Shown {
	held: RefCell<Vec<One>>,
	started: RefCell<Vec<(Handle, watch::Receiver<Reported>)>>,
	/// Objects whose sessions the bot forgot, which close next.
	retiring: RefCell<Vec<One>>,
	news: Notify,
}

impl Shown {
	/// The change a reader's call asks of the thread whose object it names,
	/// or nothing when it names none. `refusal` refuses a call the thread's
	/// control does not take.
	pub fn take(&self, called: &Called, refusal: &'static str) -> Option<Result<Asked, &'static str>> {
		let held = self.held.borrow();
		let one = held.iter().find(|one| one.handle == called.handle)?;
		let call = &called.call;
		if call.control != SET {
			return Some(Err(refusal));
		}
		if call.verb.as_str() != thread::SET {
			return Some(Err(refusal));
		}
		let Ok(set) = serde_json::from_slice::<Set>(&call.body) else {
			return Some(Err(refusal));
		};
		if !one.thread.takes(&set) {
			return Some(Err(NOT_OFFERED));
		}
		Some(Ok(Asked {
			watch: one.watch.clone(),
			set,
			parked: (one.origin.clone(), one.stem.clone()),
		}))
	}

	/// The object of the thread that runs `conversation`, and the number of
	/// its one control, so a change a member asks in the conversation is
	/// taken as a reader's call of that object is.
	pub fn setting(&self, conversation: &ConversationId) -> Option<(Handle, Held)> {
		let held = self.held.borrow();
		held.iter()
			.find(|one| &one.origin.conversation == conversation)
			.map(|one| (one.handle, SET))
	}

	/// Whether the agent of the session the conversation record `stem` names
	/// offers the command `name`, as it last reported.
	pub fn offers(&self, stem: &str, name: &str) -> bool {
		self.held
			.borrow()
			.iter()
			.any(|one| one.stem == stem && one.thread.commands().iter().any(|command| command.name == name))
	}

	/// End the object of the session the conversation record `stem` names,
	/// because the bot forgot the session.
	pub fn forget(&self, stem: &str) {
		let mut held = self.held.borrow_mut();
		if let Some(at) = held.iter().position(|one| one.stem == stem) {
			let one = held.remove(at);
			self.retiring.borrow_mut().push(one);
			self.news.notify_one();
		}
	}

	fn remove(&self, handle: Handle) -> Option<One> {
		let mut held = self.held.borrow_mut();
		let at = held.iter().position(|one| one.handle == handle)?;
		Some(held.remove(at))
	}
}

/// What a reader asked of a thread: a setting change, which settles when the
/// thread's agent answers. A change to a session whose process closed starts
/// the process again from `parked`, the session's origin and record stem.
pub struct Asked {
	watch: Watch,
	set: Set,
	parked: (Origin, String),
}

impl Asked {
	/// Ask the agent, and wait for its answer within the bound every hosting
	/// call has.
	pub async fn settle<R: Rooms>(self, env: &Env<'_, R>) -> Result<(), &'static str> {
		let Self {
			watch,
			set,
			parked: (origin, stem),
		} = self;
		match timeout(HOSTING_DEADLINE, watch.set(set.clone())).await {
			// A request the old process may have taken must never be sent again.
			Ok(Err(Unset::Ended)) => change_parked(env, set, (&origin, &stem)).await,
			answered => answer(env, answered),
		}
	}
}

/// What a reader hears of an agent's answer to a change.
fn answer<R: Rooms>(
	env: &Env<'_, R>,
	answered: Result<Result<(), Unset>, tokio::time::error::Elapsed>,
) -> Result<(), &'static str> {
	match answered {
		Ok(Ok(())) => Ok(()),
		Ok(Err(Unset::NotNow)) => Err(NOT_NOW),
		Ok(Err(Unset::Ended)) => Err(NOT_RESUMED),
		Ok(Err(Unset::Refused(why))) => {
			env.store.log(&format!("the agent refused a setting change: {why}"));
			Err(REFUSED)
		}
		Ok(Err(Unset::Unanswered)) | Err(_) => Err(UNANSWERED),
	}
}

/// Change a setting of a session whose process closed: start the process
/// again on the stored session, make the change there, and park the process
/// for the conversation's next turn.
async fn change_parked<R: Rooms>(
	env: &Env<'_, R>,
	set: Set,
	(origin, stem): (&Origin, &str),
) -> Result<(), &'static str> {
	let started = match timeout(REOPEN_WAIT, reopen(env, origin, stem)).await {
		Ok(Ok(started)) => started,
		Ok(Err(Reopened::Gone)) => return Err(NOT_RESUMED),
		Ok(Err(Reopened::Failed(why))) => {
			env.store
				.log(&format!("the agent's session could not start again: {why}"));
			return Err(NOT_RESUMED);
		}
		Err(_) => return Err(UNANSWERED),
	};
	// The session opens once it reports its settings, and takes changes then.
	let mut opening = started.watch.reported.clone();
	if !matches!(timeout(REOPEN_WAIT, opening.changed()).await, Ok(Ok(()))) {
		return Err(UNANSWERED);
	}
	let answered = timeout(HOSTING_DEADLINE, started.watch.set(set)).await;
	// A turn that started meanwhile holds the session's process, and this one
	// closes with its watch.
	let result = answer(env, answered);
	if !env.threads.borrow().holds(stem) {
		park(env, started, stem, origin);
	}
	result
}

/// Show the thread that `watch` views, whose turns run in `origin`, as an
/// object of its own, which the turns on it link. The conversation record
/// `stem` names the session: a session already shown reports into its
/// object again. None when the session does not host it, and the thread goes
/// on unshown.
pub async fn show<R: Rooms>(env: &Env<'_, R>, watch: Watch, origin: Origin, stem: &str) -> Option<Handle> {
	let shown = &env.shown_threads;
	let standing = {
		let mut held = shown.held.borrow_mut();
		held.iter_mut().find(|one| one.stem == stem).map(|one| {
			one.watch = watch.clone();
			if one.origin.direct_scope != origin.direct_scope {
				one.direct_published = false;
			}
			one.origin = origin.clone();
			one.handle
		})
	};
	if let Some(handle) = standing {
		shown.started.borrow_mut().push((handle, watch.reported.clone()));
		shown.news.notify_one();
		name_word(env, handle, &origin.conversation).await;
		publish_direct(env, handle).await;
		return Some(handle);
	}
	let control = Word::new(OPERATE).map(|word| Control { word, reference: SET });
	let opened = match Thread::new(env.harness.name().to_owned(), control) {
		Ok(thread) => within(HOSTING_DEADLINE, env.rooms.open(&thread, None))
			.await
			.map(|handle| (handle, thread))
			.map_err(|error| error.message),
		Err(refusal) => Err(refusal.to_string()),
	};
	let (handle, thread) = match opened {
		Ok(opened) => opened,
		Err(error) => {
			// tolerant: the thread runs as it would with no object, and its
			// turns link nothing.
			env.store.log(&format!("the agent's session is not shown: {error}"));
			return None;
		}
	};
	shown.started.borrow_mut().push((handle, watch.reported.clone()));
	let conversation = origin.conversation.clone();
	shown.held.borrow_mut().push(One {
		handle,
		stem: stem.to_owned(),
		thread,
		watch,
		publication: None,
		direct_watch: None,
		direct_published: false,
		origin,
		next_turn: Some(FIRST_TURN),
	});
	shown.news.notify_one();
	name_word(env, handle, &conversation).await;
	publish_direct(env, handle).await;
	Some(handle)
}

/// Write the room thread word the bot keeps for `conversation` into the
/// object, when the bot keeps one and the object does not hold it. A change
/// the session refuses leaves the object without the word, and the thread
/// goes on.
pub(super) async fn name_word<R: Rooms>(env: &Env<'_, R>, handle: Handle, conversation: &ConversationId) {
	let word = env.thread_words().get(conversation).map(|word| word.to_string());
	let Some(word) = word else {
		return;
	};
	let needs_word = env
		.shown_threads
		.held
		.borrow()
		.iter()
		.any(|one| one.handle == handle && one.thread.word() != Some(word.as_str()));
	if !needs_word {
		return;
	}
	let change = Change::Word(word);
	if let Err(error) = within(HOSTING_DEADLINE, env.rooms.change::<Thread>(handle, &change)).await {
		// tolerant: a later turn asks again while the word is missing.
		env.store.log(&format!(
			"the agent's session could not name its thread: {}",
			error.message
		));
		return;
	}
	if let Some(one) = env
		.shown_threads
		.held
		.borrow_mut()
		.iter_mut()
		.find(|one| one.handle == handle)
		&& let Err(refusal) = one.thread.apply(change)
	{
		env.store.log(&format!(
			"the agent's session could not keep its thread word: {refusal}"
		));
	}
}

/// Publish a room session's standalone watch link once a turn has posted
/// through its open thread. Republishing the same link rebinds its current
/// seat after the room reconnects.
pub(super) async fn publish<R: Rooms>(env: &Env<'_, R>, handle: Handle, conversation: &ConversationId) {
	use sha2::{Digest, Sha256};
	let publication = env.thread_words().publication(conversation);
	let Some(key) = publication else { return };
	let kept = env.shown_threads.held.borrow().iter().find_map(|one| {
		(one.handle == handle && one.thread.word().is_some())
			.then(|| one.publication.as_ref().map(|(_, link)| link.clone()))
	});
	let Some(kept) = kept else { return };
	let link = match kept {
		Some(link) => link,
		None => {
			let mut hash = Sha256::new();
			hash.update(b"rooms-bot-standing-watch-v1");
			hash.update(key.encode().as_bytes());
			let name = hash.finalize().into();
			let watch = super::feed::shown(env.config);
			let link = match within(HOSTING_DEADLINE, env.rooms.share::<Thread>(handle, &watch, Some(&name))).await {
				Ok(link) => link,
				Err(error) => {
					env.store.log(&format!(
						"the agent session could not make a watch link: {}",
						error.message
					));
					return;
				}
			};
			let mut held = env.shown_threads.held.borrow_mut();
			let Some(one) = held.iter_mut().find(|one| one.handle == handle) else {
				return;
			};
			one.publication = Some((key.clone(), link.clone()));
			link
		}
	};
	match within(
		HOSTING_DEADLINE,
		env.rooms.publish_thread(handle, conversation, &key, Some(&link)),
	)
	.await
	{
		Ok(()) if !env.minted.names(link.link(), conversation) => env.minted.record(link.link(), conversation),
		Ok(()) => {}
		Err(error) => env.store.log(&format!(
			"the room could not publish its agent session: {}",
			error.message
		)),
	}
}

/// List the turn whose transcript is `transcript` in the thread shown as
/// `handle`, after the turns it ran before, so a reader of the thread reaches
/// each, with where its ask came from. The link lands before the thread
/// lists it. A link or change the session refuses leaves the turn out of the
/// list, and the turn goes on.
pub async fn turn<R: Rooms>(
	env: &Env<'_, R>,
	handle: Handle,
	transcript: Handle,
	(asked, line): (thread::Asked, Option<LineRef>),
) {
	let reference = {
		let mut held = env.shown_threads.held.borrow_mut();
		let Some(one) = held.iter_mut().find(|one| one.handle == handle) else {
			return;
		};
		let Some(reference) = one.next_turn else {
			return;
		};
		one.next_turn = reference.0.checked_add(1).map(Held);
		reference
	};
	let Some(kind) = Word::new(transcript::KIND) else {
		return;
	};
	let change = Change::Turn(thread::Turn {
		transcript: Linked { kind, reference },
		asked,
		line,
	});
	let linked = within(HOSTING_DEADLINE, env.rooms.link(handle, reference, transcript)).await;
	let listed = match linked {
		Ok(()) => within(HOSTING_DEADLINE, env.rooms.change::<Thread>(handle, &change)).await,
		Err(error) => Err(error),
	};
	if let Err(error) = listed {
		// tolerant: the turn's own line still opens it.
		env.store
			.log(&format!("the agent's session does not list a turn: {}", error.message));
		return;
	}
	if let Some(one) = env
		.shown_threads
		.held
		.borrow_mut()
		.iter_mut()
		.find(|one| one.handle == handle)
		&& let Err(refusal) = one.thread.apply(change)
	{
		// tolerant: the host took the same change, and this copy only
		// answers which settings a call may change.
		env.store
			.log(&format!("the agent's session lists a turn it cannot hold: {refusal}"));
	}
}

/// Follow every shown thread while its process runs. `ended` resolves once
/// every process has ended, and the run returns once every object has closed.
pub async fn run<R: Rooms>(env: &Env<'_, R>, ended: impl Future<Output = ()>) {
	let mut following = FuturesUnordered::new();
	let mut ended = std::pin::pin!(ended);
	let mut serving = true;
	loop {
		let started = std::mem::take(&mut *env.shown_threads.started.borrow_mut());
		following.extend(
			started
				.into_iter()
				.map(|(handle, reported)| follow(env, handle, reported)),
		);
		let retired = std::mem::take(&mut *env.shown_threads.retiring.borrow_mut());
		for one in retired {
			withdraw_publication(env, &one).await;
			withdraw_direct(env, &one).await;
			close(env, one.handle).await;
		}
		if !serving && following.is_empty() {
			let standing: Vec<Handle> = env.shown_threads.held.borrow().iter().map(|one| one.handle).collect();
			futures_util::future::join_all(standing.into_iter().map(|handle| close(env, handle))).await;
			return;
		}
		tokio::select! {
			() = env.shown_threads.news.notified() => {}
			rooms = env.rooms.publication_seats_changed(), if serving => republish_rooms(env, &rooms).await,
			Some(()) = following.next(), if !following.is_empty() => {}
			() = &mut ended, if serving => serving = false,
		}
	}
}

/// Rebind the same watch links after a membership on the still-live hosting
/// connection acquired a new seat. The room already knows the durable word.
async fn republish_rooms<R: Rooms>(env: &Env<'_, R>, changed: &[ConversationId]) {
	let affected: Vec<_> = env
		.shown_threads
		.held
		.borrow()
		.iter()
		.filter(|one| {
			one.origin.kind == Kind::Room && one.publication.is_some() && changed.contains(&one.origin.conversation)
		})
		.map(|one| (one.handle, one.origin.conversation.clone()))
		.collect();
	for (handle, conversation) in affected {
		publish(env, handle, &conversation).await;
	}
}

/// Send what the thread shown as `handle` reports until its process ends.
/// The object stands, and the session's next process follows it again.
async fn follow<R: Rooms>(env: &Env<'_, R>, handle: Handle, mut reported: watch::Receiver<Reported>) {
	let mut seen = Reported::default();
	while reported.changed().await.is_ok() {
		let latest = reported.borrow_and_update().clone();
		let sent = send(env, handle, &seen, &latest).await;
		seen = latest;
		if let Err(error) = sent {
			env.store
				.log(&format!("the agent's session stops being shown: {error}"));
			return withdraw(env, handle).await;
		}
	}
}

/// Close the object shown as `handle`, then withdraw it.
async fn close<R: Rooms>(env: &Env<'_, R>, handle: Handle) {
	let closed = Change::End(Status::Closed);
	if let Err(error) = within(HOSTING_DEADLINE, env.rooms.change::<Thread>(handle, &closed)).await {
		// tolerant: withdrawing the object next ends it for every reader.
		env.store
			.log(&format!("the agent's session could not close: {}", error.message));
	}
	withdraw(env, handle).await;
}

/// Send each part of `latest` that differs from `seen`. A part the kind
/// refuses is not sent and the object keeps what it held.
async fn send<R: Rooms>(env: &Env<'_, R>, handle: Handle, seen: &Reported, latest: &Reported) -> Result<(), String> {
	let mut changes = Vec::new();
	if seen.settings != latest.settings {
		changes.push(Change::Settings(latest.settings.clone()));
	}
	if seen.commands != latest.commands {
		changes.push(Change::Commands(latest.commands.clone()));
	}
	if let Some(context) = latest.context
		&& seen.context != latest.context
	{
		changes.push(Change::Context(context));
	}
	for change in changes {
		let taken = {
			let mut held = env.shown_threads.held.borrow_mut();
			let Some(one) = held.iter_mut().find(|one| one.handle == handle) else {
				return Ok(());
			};
			one.thread.apply(change.clone())
		};
		if let Err(refusal) = taken {
			// tolerant: the object keeps the part as it was, and the next
			// report that fits replaces it.
			env.store
				.log(&format!("the agent reported what its session cannot show: {refusal}"));
			continue;
		}
		within(HOSTING_DEADLINE, env.rooms.change::<Thread>(handle, &change))
			.await
			.map_err(|error| error.message)?;
	}
	Ok(())
}

async fn withdraw<R: Rooms>(env: &Env<'_, R>, handle: Handle) {
	if let Some(one) = env.shown_threads.remove(handle) {
		withdraw_publication(env, &one).await;
		withdraw_direct(env, &one).await;
	}
	if let Err(error) = within(HOSTING_DEADLINE, env.rooms.withdraw(handle)).await {
		// tolerant: the object ends as lost with the connection, and no turn
		// links it again.
		env.store.log(&format!(
			"the agent's session could not be withdrawn: {}",
			error.message
		));
	}
}

async fn withdraw_publication<R: Rooms>(env: &Env<'_, R>, one: &One) {
	if let Some((key, _)) = &one.publication
		&& let Err(error) = within(
			HOSTING_DEADLINE,
			env.rooms
				.publish_thread(one.handle, &one.origin.conversation, key, None),
		)
		.await
	{
		env.store.log(&format!(
			"the room could not withdraw its agent session: {}",
			error.message
		));
	}
}
