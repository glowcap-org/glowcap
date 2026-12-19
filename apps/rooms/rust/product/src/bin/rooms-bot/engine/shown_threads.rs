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
//! settings starts. The object closes and is withdrawn when its conversation
//! leaves, the bot forgets the session, or the bot stops. The standing view
//! budget can close an idle shared view and keep it as history. On shutdown
//! the processes end before the remaining objects close.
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
	reopen::{Reopened, park, reopen},
};
use crate::bot::{
	ledger::MAX_OPEN,
	record::OPERATE,
	rooms::{Called, ConversationId, Handle, Kind, LineLink, Rooms, Scope},
	runner::thread::{Reported, Threads, Unset, Watch, vacated},
};
use futures_util::{StreamExt, stream::FuturesUnordered};
use rooms_application::{
	agents::thread::{self, Change, Set, Status, Thread},
	live::{Control, Held, Linked, Live, transcript},
	room::line_ref::LineRef,
	word::Word,
};
use std::cell::RefCell;
mod direct;
mod publication;
mod reports;
mod routes;
mod setup;
pub(super) mod turn_link;
use direct::{publish_direct, withdraw_direct};
pub(super) use publication::publish;
use reports::Following;
use tokio::{
	sync::{Notify, watch},
	time::timeout,
};
use turn_link::Disposition;

/// The number the thread's one control goes by.
const SET: Held = Held(1);
/// The number the thread's first turn goes by. Each later turn takes the next.
const FIRST_TURN: Held = Held(2);
/// Refuses a setting the agent does not offer, or a value the setting does
/// not take.
const NOT_OFFERED: &str = "The agent does not offer that setting.";
/// Refuses a change to a session the bot could not start again.
const NOT_RESUMED: &str = "The agent could not start again. Send it a message.";
const VIEW_RETIRED: &str = "This agent session view closed. Open the current session and try again.";
const SHARED_SESSION_LOST: &str = "The shared agent lost its session history. Send the details it needs again, or include your task handle if you saved one.";
const SHARED_SESSION_NOT_SAVED: &str =
	"The bot could not save the shared agent session. Ask the bot operator to check it before retrying.";
/// Refuses a change the agent's session cannot take now: it is not open,
/// or it still waits on earlier changes.
const NOT_NOW: &str = "The agent cannot take a change now. Try again.";
/// Refuses a change the agent refused.
const REFUSED: &str = "The agent refused the change.";
/// A change without an answer may have taken effect.
const UNANSWERED: &str = "The agent did not confirm whether the setting changed.";

/// A standing view belongs to its conversation and, in a DM, its exact callback.
#[derive(Clone, PartialEq, Eq)]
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
	/// The object's state through the last confirmed host change.
	thread: Thread,
	watch: Watch,
	publication: Option<publication::Watch>,
	direct_watch: Option<LineLink>,
	retry_after: Option<tokio::time::Instant>,
	/// The public watch once its exact route has accepted the publication.
	advertised_link: Option<LineLink>,
	origin: Origin,
	admitted: u64,
	reporting: reports::Reporting,
	/// The number the next turn goes by, or none once every number is taken.
	next_turn: Option<Held>,
	turn_links: turn_link::Pending,
}

struct Retiring {
	view: One,
	disposition: Disposition,
}

/// The threads shown as objects, and the reports of those not yet followed.
#[derive(Default)]
pub struct Shown {
	held: RefCell<Vec<One>>,
	started: RefCell<Vec<Following>>,
	shared: RefCell<turn_link::Shared>,
	/// Removed views whose host cleanup is ready to start.
	retiring: RefCell<Vec<Retiring>>,
	news: Notify,
}

impl Shown {
	pub(super) fn require_view(&self, handle: Handle) -> Result<(), &'static str> {
		if self.held.borrow().iter().any(|one| one.handle == handle) {
			Ok(())
		} else {
			Err(VIEW_RETIRED)
		}
	}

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
		let set = match setup::Request::read(one, &call.body) {
			Ok(set) => set,
			Err(()) => return Some(Err(NOT_OFFERED)),
		};
		Some(Ok(Asked {
			handle: one.handle,
			watch: one.watch.clone(),
			set,
			parked: (one.origin.clone(), one.stem.clone()),
		}))
	}

	/// The current view's setting control and whether its standing watch names it.
	pub fn setting(
		&self,
		conversation: &ConversationId,
		route: Option<&Scope>,
		link: &str,
	) -> Option<(Handle, Held, bool)> {
		let held = self.held.borrow();
		held.iter()
			.find(|one| {
				&one.origin.conversation == conversation
					&& one
						.origin
						.direct_scope
						.as_ref()
						.is_none_or(|scope| route == Some(scope))
			})
			.map(|one| {
				let standing = one.advertised_link.as_ref().is_some_and(|watch| watch.link() == link);
				(one.handle, SET, standing)
			})
	}

	/// Whether the agent of the session the conversation record `stem` names
	/// offers the command `name`, as it last reported.
	pub fn offers(&self, stem: &str, origin: &Origin, name: &str) -> bool {
		self.held.borrow().iter().any(|one| {
			one.stem == stem && one.origin == *origin && one.watch.reported.borrow().offers(&one.thread, name)
		})
	}

	/// End the object of the session the conversation record `stem` names,
	/// because the bot forgot the session.
	pub fn forget(&self, stem: &str) {
		self.shared.borrow_mut().forget(stem);
		let mut held = self.held.borrow_mut();
		if let Some(at) = held.iter().position(|one| one.stem == stem) {
			self.retire(held.remove(at), Disposition::CloseAndWithdraw);
		}
	}

	/// Retire every view of the provider session that was lost.
	pub fn forget_shared(&self) {
		self.shared.borrow_mut().reset();
		self.started.borrow_mut().clear();
		let mut held = self.held.borrow_mut();
		for one in held.drain(..) {
			self.retire(one, Disposition::Archive(Status::Reset));
		}
	}

	fn retire(&self, mut view: One, disposition: Disposition) {
		view.turn_links.retire();
		view.reporting.stop();
		self.retiring.borrow_mut().push(Retiring { view, disposition });
		self.news.notify_one();
	}

	fn update_shared_watch(&self, watch: &Watch) {
		for one in self.held.borrow_mut().iter_mut() {
			if !one.watch.is_offer() {
				one.set_watch(watch);
			}
		}
	}
}

/// What a reader asked of a thread: a setting change, which settles when the
/// thread's agent answers. A change to a session whose process closed starts
/// the process again from `parked`, the session's origin and record stem.
pub struct Asked {
	handle: Handle,
	watch: Watch,
	set: setup::Request,
	parked: (Origin, String),
}

impl Asked {
	pub fn prepares(&self) -> bool {
		matches!(self.set, setup::Request::Prepare { .. })
	}

	/// Ask the agent, and wait for its answer within the bound every hosting
	/// call has.
	pub async fn settle<R: Rooms>(self, env: &Env<'_, R>) -> Result<(), &'static str> {
		let Self {
			handle,
			watch,
			set,
			parked: (origin, stem),
		} = self;
		let setup::Request::Change(set) = set else {
			return setup::start(env, handle, &origin, &stem).await;
		};
		// All views of a shared agent follow the same live watch. Send the
		// change there even during work, and serialize only opening a worker.
		if let Some(scope) = &origin.direct_scope {
			within(HOSTING_DEADLINE, env.rooms.scoped_base(scope))
				.await
				.map_err(|_| NOT_NOW)?
				.ok_or(VIEW_RETIRED)?;
		}
		if env.config.shared_session() || origin.direct_scope.is_some() {
			env.shown_threads.require_view(handle)?;
		}
		match timeout(HOSTING_DEADLINE, watch.set(set.clone())).await {
			// A request the old process may have taken must never be sent again.
			Ok(Err(Unset::Ended)) => change_parked(env, set, (handle, &origin, &stem)).await,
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
	(handle, origin, stem): (Handle, &Origin, &str),
) -> Result<(), &'static str> {
	let wait = crate::bot::fault::reopen_wait();
	let shared = env.config.shared_session();
	let _agent = if shared {
		let lease = timeout(wait, env.shared_agent.lock()).await.map_err(|_| UNANSWERED)?;
		env.shown_threads.require_view(handle)?;
		Some(lease)
	} else {
		None
	};
	let agent_stem = if shared {
		crate::bot::harness_sessions::SHARED_STEM
	} else {
		stem
	};
	loop {
		if timeout(wait, vacated(&env.threads, agent_stem)).await.is_err() {
			return Err(UNANSWERED);
		}
		if shared || origin.direct_scope.is_some() {
			env.shown_threads.require_view(handle)?;
		}
		// A thread parked meanwhile takes the change itself.
		let watch = env.threads.borrow().watch(agent_stem);
		let Some(watch) = watch else {
			break;
		};
		match timeout(HOSTING_DEADLINE, watch.set(set.clone())).await {
			// The parked thread is closing on its idle bound, and it reads
			// parked until its task ends. Let go of it, so the stem reads
			// closing, and wait for it to end before starting it again.
			Ok(Err(Unset::Ended)) => {
				env.threads.borrow_mut().let_go_parked(agent_stem);
			}
			answered => return answer(env, answered),
		}
	}
	let _opening = Threads::opening(&env.threads, agent_stem);
	let started = match timeout(wait, reopen(env, origin, stem)).await {
		Ok(Ok(started)) => started,
		Ok(Err(Reopened::Gone)) => return Err(NOT_RESUMED),
		Ok(Err(Reopened::SharedSessionLost)) => return Err(SHARED_SESSION_LOST),
		Ok(Err(Reopened::SharedSessionNotSaved(error))) => {
			let file = crate::bot::harness_sessions::SHARED_FILE;
			env.store
				.log(&format!("a setting change could not keep {file}: {error}"));
			return Err(SHARED_SESSION_NOT_SAVED);
		}
		Ok(Err(Reopened::Failed(why))) => {
			env.store
				.log(&format!("the agent's session could not start again: {why}"));
			return Err(NOT_RESUMED);
		}
		Err(_) => return Err(UNANSWERED),
	};
	// A shared reopen already confirmed the session. Its provider may omit
	// settings and other reports when resuming.
	if !shared {
		let mut opening = started.watch.reported.clone();
		if !matches!(timeout(wait, opening.changed()).await, Ok(Ok(()))) {
			return Err(UNANSWERED);
		}
	}
	// The provider is shared, but this call still belongs to its exact view.
	// Preserve the resumed worker for other views even if this one departed.
	if shared && let Err(retired) = env.shown_threads.require_view(handle) {
		park(started);
		return Err(retired);
	}
	let answered = timeout(HOSTING_DEADLINE, started.watch.set(set)).await;
	let result = answer(env, answered);
	park(started);
	result
}

/// Show the thread whose turns run in `origin` as an
/// object of its own, which the turns on it link. The conversation record
/// `stem` names the session. A shared publication reads the current watch
/// again once an asynchronous open settles.
pub async fn show<R: Rooms>(
	env: &Env<'_, R>,
	watch: Option<Watch>,
	origin: Origin,
	stem: &str,
	admitted: u64,
) -> Option<Handle> {
	let shown = &env.shown_threads;
	let offer = watch.as_ref().is_some_and(Watch::is_offer);
	let current_watch = || {
		if offer && (!shown.shared.borrow().offering(stem) || shown.held.borrow().iter().any(|one| one.stem == stem)) {
			return None;
		}
		watch.clone().or_else(|| shown.shared.borrow().watch_for(stem))
	};
	let watch = current_watch()?;
	let standing = {
		let mut held = shown.held.borrow_mut();
		let prior = held.iter().position(|one| one.stem == stem);
		match prior {
			Some(at) if held[at].origin == origin => {
				let one = &mut held[at];
				one.set_watch(&watch);
				Some(one.handle)
			}
			Some(at) if !env.config.shared_session() => {
				// A replacement turn keeps its saved workspace but must publish a fresh view.
				shown.retire(held.remove(at), Disposition::CloseAndWithdraw);
				None
			}
			Some(_) => return None,
			None => None,
		}
	};
	if let Some(handle) = standing {
		name_word(env, handle, &origin.conversation).await;
		publish_direct(env, handle).await;
		return Some(handle);
	}
	let control = Word::new(OPERATE).map(|word| Control { word, reference: SET });
	let thread = Thread::new(env.harness.name().to_owned(), control).map(|thread| {
		let thread = thread.with_shared_settings(env.config.shared_session());
		if offer { thread.offer_setup() } else { thread }
	});
	let opened = match thread {
		Ok(thread) => turn_link::open_standing(env, &thread)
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
	// An open may finish after a workspace inspection saw its host end.
	if shown.shared.borrow().host_has_ended(handle) {
		return None;
	}
	let Some(watch) = current_watch() else {
		turn_link::retire(env, handle, Disposition::Withdraw, None).await;
		return None;
	};
	// A DM offer may have landed while the first turn opened its object.
	// Preserve the already published link and discard the redundant host.
	let existing = shown
		.held
		.borrow_mut()
		.iter_mut()
		.find(|one| one.stem == stem)
		.map(|one| {
			if one.origin == origin {
				one.set_watch(&watch);
				Some(one.handle)
			} else {
				None
			}
		});
	if let Some(existing) = existing {
		turn_link::retire(env, handle, Disposition::Withdraw, None).await;
		return existing;
	}
	let conversation = origin.conversation.clone();
	let (reporting, following) = Following::new(handle, watch.reported.clone());
	let one = One {
		handle,
		stem: stem.to_owned(),
		thread,
		watch,
		publication: None,
		direct_watch: None,
		retry_after: None,
		advertised_link: None,
		origin,
		admitted,
		reporting,
		next_turn: Some(FIRST_TURN),
		turn_links: turn_link::Pending::default(),
	};
	shown.started.borrow_mut().push(following);
	shown.held.borrow_mut().push(one);
	shown.news.notify_one();
	name_word(env, handle, &conversation).await;
	publish_direct(env, handle).await;
	Some(handle)
}

/// Write the room thread word the bot keeps for `conversation` into the
/// object, when the bot keeps one and the object does not hold it. A change
/// the session refuses leaves the object without the word, and the thread
/// goes on.
async fn name_word<R: Rooms>(env: &Env<'_, R>, handle: Handle, conversation: &ConversationId) {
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

/// List the turn whose transcript is `transcript` in the thread shown as
/// `handle`, after the turns it ran before, so a reader of the thread reaches
/// each, with where its ask came from. The link lands before the thread
/// lists it. A link or change the session refuses leaves the turn out of the
/// list, and the turn goes on.
pub async fn turn<R: Rooms>(
	env: &Env<'_, R>,
	handle: Handle,
	feed: &super::feed::Feed,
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
	let posted = line.is_some();
	let change = Change::Turn(thread::Turn {
		transcript: Linked { kind, reference },
		asked,
		act_link: line.as_ref().map(|_| feed.link().link().to_owned()),
		line,
	});
	let linked = within(HOSTING_DEADLINE, env.rooms.link(handle, reference, feed.handle())).await;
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
	if posted {
		env.minted.record(feed.link().link(), handle);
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

/// Follow the provider for each standing view. `ended` resolves once every
/// process has ended, and the run returns once every object has closed.
pub async fn run<R: Rooms>(env: &Env<'_, R>, ended: impl Future<Output = ()>) {
	env.rooms.publication_probe();
	let mut following = FuturesUnordered::new();
	let mut publishing = FuturesUnordered::new();
	let mut retiring = FuturesUnordered::new();
	let mut ended = std::pin::pin!(ended);
	let mut serving = true;
	loop {
		if serving {
			publishing.extend(
				turn_link::ready(env, publishing.len(), retiring.len())
					.into_iter()
					.map(|job| turn_link::show(env, job)),
			);
		}
		let started = std::mem::take(&mut *env.shown_threads.started.borrow_mut());
		following.extend(started.into_iter().map(|started| reports::follow(env, started)));
		let retired = {
			let shared = env.shown_threads.shared.borrow();
			let mut waiting = env.shown_threads.retiring.borrow_mut();
			waiting
				.extract_if(.., |retired| {
					!serving || turn_link::retirement_ready(&retired.view, &shared)
				})
				.take(MAX_OPEN.saturating_sub(retiring.len()))
				.collect::<Vec<_>>()
		};
		retiring.extend(retired.into_iter().map(|retired| async move {
			let Retiring { view, disposition } = retired;
			turn_link::retire(env, view.handle, disposition, Some(&view)).await;
		}));
		if !serving && following.is_empty() && retiring.is_empty() {
			let standing = std::mem::take(&mut *env.shown_threads.held.borrow_mut());
			futures_util::future::join_all(standing.into_iter().map(|one| async move {
				turn_link::retire(env, one.handle, Disposition::CloseAndWithdraw, Some(&one)).await;
			}))
			.await;
			return;
		}
		tokio::select! {
			() = env.shown_threads.news.notified() => {}
			rooms = env.rooms.publication_seats_changed(), if serving => turn_link::reseated(&env.shown_threads, &rooms),
			routes = env.rooms.publication_routes(), if serving => {
				if routes::inspect(&env.shown_threads, &routes) {
					env.operator.changed();
				}
			}
			Some(()) = following.next(), if !following.is_empty() => {}
			Some(()) = publishing.next(), if !publishing.is_empty() => {}
			Some(()) = retiring.next(), if !retiring.is_empty() => {}
			() = &mut ended, if serving => {
				serving = false;
				publishing.clear();
				for one in env.shown_threads.held.borrow().iter() {
					one.reporting.stop();
				}
			}
		}
	}
}
