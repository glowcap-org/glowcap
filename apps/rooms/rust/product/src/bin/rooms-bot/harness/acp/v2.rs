//! The bot's side of an ACP version 2 adapter, as an exchange that does no
//! I/O. Version 2 answers a prompt once the prompt is inserted in the
//! conversation, under a message id, and reports the agent's foreground work
//! as a state of its own: `running` while it goes on, then `idle` with the
//! reason it stopped. Words said while the agent works steer it through the
//! prompt delivery proposal when the adapter advertises steering, as a plain
//! prompt when the adapter is known to steer one, and otherwise wait for the
//! work to end. A turn settles once every prompt is answered, the agent's
//! work has ended, whether a prompt joined it or the agent began it, and
//! nothing is held. The next turn prompts the same session, Stop cancels its
//! work with `session/cancel`, and the session closes with `session/close`.
mod work;

use super::{
	asked::Asked,
	ceiling::Ceiling,
	reported,
	rpc::{self, Refusal},
	run::{self, Requests, Setup},
};
use crate::bot::harness::{Exchanged, FailureKind, Signal, Thread, lines};
use rooms_application::live::transcript::Answer;
use serde_json::{Value, json};
use std::collections::{BTreeSet, VecDeque};
use work::Work;

/// The protocol version this client speaks.
const VERSION: u64 = 2;

/// The exchange with one ACP version 2 adapter process.
pub struct Client {
	setup: Setup,
	/// The requests the adapter made that wait for an answer.
	asked: Asked,
	requests: Requests,
	stage: Stage,
	/// Messages that wait for the agent's work to end, oldest first.
	held: VecDeque<String>,
	work: Work,
	changing: reported::Changing,
}

/// What the adapter offers, from its answer to `initialize`.
#[derive(Clone, Copy, Debug)]
struct Offers {
	/// Whether a session takes the bot's system prompt.
	system_prompt: bool,
	/// Whether a prompt can steer work under way, by prompt delivery's
	/// `steer`.
	steer: bool,
}

impl Offers {
	fn of(initialized: &Value) -> Self {
		let offered = |pointer: &str| initialized.pointer(pointer).is_some_and(Value::is_object);
		Self {
			system_prompt: offered("/capabilities/session/systemPrompt"),
			steer: offered("/capabilities/session/prompt/delivery/steer"),
		}
	}
}

/// A session the adapter opened. Version 2 resumes every session, so a later
/// run can always continue it.
struct Session {
	id: String,
	offers: Offers,
}

/// Where the run stands.
enum Stage {
	/// `initialize`, by request id, is in flight.
	Starting(u64),
	/// The request that opens the session is in flight. A resume reports
	/// whether the session is busy before it answers, which `busy` keeps.
	Opening { id: u64, offers: Offers, busy: bool },
	/// The model is being set.
	Choosing { id: u64, session: Session, busy: bool },
	/// The session is open, and prompts go to it.
	Open(Open),
	/// `session/close`, by request id, is in flight.
	Closing(u64),
	/// The thread failed, closed, or never started.
	Done,
}

/// An open session, and where each prompt of the turn stands. A prompt joins
/// the work under way where the adapter echoes its message, because the echo
/// and the work's `idle` share one stream of updates. The adapter's answer
/// to a prompt names that message, and it may come before or after the echo,
/// even after the work ends, so a prompt is matched to its work by message
/// id. An adapter that never echoes leaves the run owed until its deadline.
/// The agent may write a user message of its own, which the bot cannot tell
/// from an echo, so an echo counts only when it names a message the adapter
/// answered this turn with, or arrives while a prompt of this turn is being
/// inserted. A turn that was cancelled or failed owns nothing it sends after,
/// so the prompts it left are dropped as the adapter answers them.
struct Open {
	session: Session,
	/// Whether the agent last reported foreground work under way.
	busy: bool,
	/// The prompts sent and not yet answered, by request id.
	inserting: BTreeSet<u64>,
	/// The prompts answered whose echo has not been read, by message id.
	unechoed: BTreeSet<String>,
	/// The messages of this run echoed into the work under way.
	echoed: BTreeSet<String>,
	/// The messages of this turn whose work ended, or which it dropped.
	finished: BTreeSet<String>,
	/// The messages earlier turns dropped before their echo was read, oldest
	/// first. A late echo of one belongs to no turn.
	abandoned: VecDeque<String>,
	/// Whether the turn was cancelled or failed.
	dropped: bool,
}

/// The most dropped messages a thread remembers. Each Stop leaves at most the
/// few prompts of its turn, and an adapter echoes a message soon after it
/// answers it, so an older one is past echoing.
const MAX_ABANDONED: usize = 32;

impl Open {
	fn new(session: Session, busy: bool) -> Self {
		Self {
			session,
			busy,
			inserting: BTreeSet::new(),
			unechoed: BTreeSet::new(),
			echoed: BTreeSet::new(),
			finished: BTreeSet::new(),
			abandoned: VecDeque::new(),
			dropped: false,
		}
	}

	/// Remember `message` as dropped, so its late echo joins nothing.
	fn abandon(&mut self, message: String) {
		if self.abandoned.len() == MAX_ABANDONED {
			self.abandoned.pop_front();
		}
		self.abandoned.push_back(message);
	}

	/// Whether a prompt of this run waits for work to end.
	fn owed(&self) -> bool {
		!self.inserting.is_empty() || !self.unechoed.is_empty() || !self.echoed.is_empty()
	}

	/// Whether a prompt of this run joined the work under way.
	fn joined_work(&self) -> bool {
		!self.echoed.is_empty()
	}

	/// No work is under way or owed, so a prompt starts new work.
	fn quiet(&self) -> bool {
		!self.busy && !self.owed()
	}

	/// The prompt the adapter answered with `message` is inserted. Its echo
	/// may already have been read, and its work may already have ended.
	fn answered(&mut self, message: &str) {
		if self.dropped {
			self.abandon(message.to_owned());
		} else if !self.echoed.contains(message) && !self.finished.contains(message) {
			self.unechoed.insert(message.to_owned());
		}
	}

	/// The adapter echoed `message`. Whether this is where the run's prompts
	/// first joined the work under way, so that what the work said before was
	/// not said to them. The echo marks that place whether the adapter answered
	/// the prompt before it or after.
	fn note_echo(&mut self, message: &str) -> bool {
		if let Some(at) = self.abandoned.iter().position(|dropped| dropped == message) {
			self.abandoned.remove(at);
			return false;
		}
		let ours = self.unechoed.remove(message) || !self.inserting.is_empty();
		if !ours || self.dropped || self.finished.contains(message) {
			return false;
		}
		let first = self.echoed.is_empty();
		self.echoed.insert(message.to_owned());
		first
	}

	/// The work under way ended, with every message echoed into it. A prompt
	/// answered and not yet echoed joins later work.
	fn ended(&mut self) {
		self.busy = false;
		self.finished.append(&mut self.echoed);
	}

	/// The turn ends here. Prompts answered and not yet echoed are dropped,
	/// and so are those still being inserted once the adapter answers them.
	/// Whether the adapter has anything of the turn left to cancel.
	fn drop_turn(&mut self) -> bool {
		let running = self.busy || self.owed();
		self.dropped = true;
		for message in std::mem::take(&mut self.unechoed) {
			self.abandon(message);
		}
		running
	}

	/// A new turn starts on the session.
	fn next_turn(&mut self) {
		self.dropped = false;
		self.finished.clear();
	}
}

impl Client {
	pub fn new(setup: Setup) -> Self {
		Self {
			asked: Asked::new(Ceiling::new(setup.permission, &setup.cwd)),
			setup,
			requests: Requests::default(),
			stage: Stage::Done,
			held: VecDeque::new(),
			work: Work::default(),
			changing: reported::Changing::default(),
		}
	}

	fn started(&mut self, outcome: Result<Value, Refusal>, out: &mut Exchanged) {
		let initialized = match outcome {
			Ok(initialized) => initialized,
			Err(refusal) => return self.fail(run::refusal_kind(&refusal), refusal.message, out),
		};
		if let Err((kind, detail)) = run::version(&initialized, VERSION) {
			return self.fail(kind, detail, out);
		}
		if !initialized
			.pointer("/capabilities/session")
			.is_some_and(Value::is_object)
		{
			return self.fail(FailureKind::Declined, "the adapter offers no sessions".into(), out);
		}
		let offers = Offers::of(&initialized);
		let mut params = match self.setup.opening(offers.system_prompt) {
			Ok(params) => params,
			Err((kind, detail)) => return self.fail(kind, detail, out),
		};
		let method = match &self.setup.resume {
			None => "session/new",
			Some(session) => {
				params["sessionId"] = Value::String(session.clone());
				"session/resume"
			}
		};
		let (id, line) = self.requests.line(method, params);
		out.lines.push(line);
		self.stage = Stage::Opening {
			id,
			offers,
			busy: false,
		};
	}

	fn opened(&mut self, outcome: Result<Value, Refusal>, offers: Offers, busy: bool, out: &mut Exchanged) {
		let opened = match outcome {
			Ok(opened) => opened,
			Err(refusal) => {
				let (kind, detail) = self.setup.not_opened(refusal);
				return self.fail(kind, detail, out);
			}
		};
		let id = match self.setup.session_id(&opened) {
			Ok(id) => id,
			Err((kind, detail)) => return self.fail(kind, detail, out),
		};
		out.signals.push(Signal::Session(id.clone()));
		out.signals.extend(reported::settings(&opened).map(Signal::Thread));
		let session = Session { id, offers };
		let Some(model) = self.setup.model.clone() else {
			return self.enter(Open::new(session, busy), out);
		};
		match run::model_option(&opened, &model) {
			Err(detail) => self.fail(FailureKind::Declined, detail, out),
			Ok(None) => self.enter(Open::new(session, busy), out),
			Ok(Some(config)) => {
				let params = json!({"sessionId": session.id, "configId": config, "type": "id", "value": model});
				let (id, line) = self.requests.line("session/set_config_option", params);
				out.lines.push(line);
				self.stage = Stage::Choosing { id, session, busy };
			}
		}
	}

	/// The session is open, and what is held is sent.
	fn enter(&mut self, open: Open, out: &mut Exchanged) {
		self.stage = Stage::Open(open);
		self.send(out);
	}

	/// Send what is held, oldest first. A prompt to a quiet session starts new
	/// work. Otherwise it steers the work under way when the adapter steers,
	/// with prompt delivery's `steer` where the adapter advertises it, and
	/// waits for that work to end when it does not. The adapter takes
	/// steers in the order they arrive, and a steer the work ends before
	/// taking starts the next work. A prompt carries no idempotency key: a
	/// run tried again runs a new adapter process, after the work of the
	/// last try ended unfinished, so the prompt is meant to go in again.
	fn send(&mut self, out: &mut Exchanged) {
		let Stage::Open(open) = &mut self.stage else {
			return;
		};
		while let Some(text) = self.held.front() {
			let quiet = open.quiet();
			let delivery = open.session.offers.steer;
			if !quiet && !delivery && !self.setup.steers_busy {
				return;
			}
			let mut params = json!({"sessionId": open.session.id, "prompt": [{"type": "text", "text": text}]});
			if !quiet && delivery {
				params["delivery"] = json!("steer");
			}
			self.held.pop_front();
			let (id, line) = self.requests.line("session/prompt", params);
			out.lines.push(line);
			open.inserting.insert(id);
		}
	}

	/// A `state_update`. Work ends at an `idle` that follows another state,
	/// and every prompt echoed by then joined it. Any other `idle` repeats
	/// a state already known. Work a prompt of this run joined answers with
	/// its stop reason, and other work, such as work the agent began on its
	/// own, answers nothing. `unknown` says the agent lost sight of its work,
	/// which leaves the last state known in place until a later one replaces
	/// it.
	fn reported(&mut self, state: &str, update: &Value, out: &mut Exchanged) {
		let Stage::Open(open) = &mut self.stage else {
			return;
		};
		match state {
			"idle" if open.busy => {
				// A dropped turn has already ended.
				let ours = open.joined_work() && !open.dropped;
				open.ended();
				// Taken either way, so work no prompt of this run joined
				// leaves nothing in the next answer.
				let answer = self.work.answer();
				if ours {
					match stopped(update) {
						None => out.signals.push(Signal::Final(answer)),
						Some((kind, detail)) => return self.turn_failed(kind, detail, out),
					}
				}
				self.send(out);
			}
			state => open.busy = busy_after(state, open.busy),
		}
	}

	/// The turn ends with `kind`. A failure that ends the thread ends the
	/// session too. Any other drops what the turn holds, cancels what the
	/// adapter still runs of it, and leaves the session open for the next turn.
	fn turn_failed(&mut self, kind: FailureKind, detail: String, out: &mut Exchanged) {
		let Stage::Open(open) = &mut self.stage else {
			return;
		};
		if run::ends_thread(kind) {
			return self.fail(kind, detail, out);
		}
		out.signals.push(Signal::Failure(kind, detail));
		self.held.clear();
		if open.drop_turn() {
			out.lines.push(cancel(&open.session));
		}
	}
}

/// The notification that cancels the work under way in `session`.
fn cancel(session: &Session) -> String {
	rpc::notification("session/cancel", json!({"sessionId": session.id}))
}

/// Whether the session is busy after it reports `state`, when it was `last`.
/// `unknown` leaves the last state known in place.
fn busy_after(state: &str, last: bool) -> bool {
	match state {
		"idle" => false,
		"unknown" => last,
		_ => true,
	}
}

/// Why work that went idle gave no answer, or none when it ended with one.
/// `error` carries the failure as an error object, and an adapter that
/// reports no stop reason is taken at its answer.
fn stopped(update: &Value) -> Option<(FailureKind, String)> {
	match lines::str_at(update, "/stopReason") {
		None => None,
		Some("error") => {
			let error = update.get("error").filter(|error| !error.is_null()).map(rpc::refusal);
			Some(error.map_or_else(
				|| (FailureKind::Crash, "the agent's work failed".to_owned()),
				|refusal| (run::refusal_kind(&refusal), refusal.message),
			))
		}
		Some(reason) => run::stopped(reason),
	}
}

impl Client {
	/// The session the run's updates name, once it is known.
	pub(super) fn session(&self) -> Option<&str> {
		match &self.stage {
			Stage::Opening { .. } => self.setup.resume.as_deref(),
			Stage::Choosing { session, .. } => Some(&session.id),
			Stage::Open(open) => Some(&open.session.id),
			Stage::Starting(_) | Stage::Closing(_) | Stage::Done => None,
		}
	}
}

impl Thread for Client {
	/// The runner's names for messages are its own: version 2 names a message
	/// once the adapter inserts it.
	fn open(&mut self, _id: &str, prompt: &str) -> Vec<String> {
		// An empty prompt opens the session and asks it nothing.
		if !prompt.is_empty() {
			self.held.push_back(prompt.to_owned());
		}
		let params = json!({
			"protocolVersion": VERSION,
			"info": run::info(),
			"capabilities": {"elicitation": {"form": {}}},
		});
		let (id, line) = self.requests.line("initialize", params);
		self.stage = Stage::Starting(id);
		vec![line]
	}

	fn say(&mut self, _id: &str, text: &str) -> Vec<String> {
		let mut out = Exchanged::default();
		self.held.push_back(text.to_owned());
		self.send(&mut out);
		out.lines
	}

	/// An edit that waits for its diff begins before anything else the
	/// adapter wrote after it.
	fn read(&mut self, line: &str) -> Exchanged {
		let before = lines::parse(line)
			.map(|message| self.work.before(&message))
			.unwrap_or_default();
		let mut out = run::read(self, line);
		out.signals.splice(0..0, before);
		out
	}

	fn settled(&self) -> bool {
		match &self.stage {
			Stage::Open(open) => open.quiet() && self.held.is_empty(),
			Stage::Done => true,
			_ => false,
		}
	}

	fn next(&mut self, id: &str, prompt: &str) -> Option<Vec<String>> {
		if !self.ready() {
			return None;
		}
		if let Stage::Open(open) = &mut self.stage {
			open.next_turn();
		}
		self.work.next_turn();
		Some(self.say(id, prompt))
	}

	/// What waits to be said is dropped, and the adapter is told to cancel
	/// whatever it still runs of the turn. The turn settles once the work
	/// under way reports `idle`.
	fn cancel(&mut self) -> Option<Exchanged> {
		let Stage::Open(open) = &mut self.stage else {
			return None;
		};
		self.held.clear();
		let cancel = open.drop_turn().then(|| cancel(&open.session));
		let mut out = self.asked.cancel();
		out.lines.splice(0..0, cancel);
		Some(out)
	}

	fn answer(&mut self, key: &str, answer: Option<Answer>) -> Exchanged {
		self.asked.answer(key, answer)
	}

	fn close(&mut self) -> Vec<String> {
		self.held.clear();
		let mut lines = self.asked.cancel().lines;
		if let Stage::Open(open) = std::mem::replace(&mut self.stage, Stage::Done) {
			let (id, line) = self
				.requests
				.line("session/close", json!({"sessionId": open.session.id}));
			self.stage = Stage::Closing(id);
			lines.push(line);
		}
		lines
	}

	/// The agent may be working on its own, which a prompt steers or waits
	/// for as it does in any turn.
	fn ready(&self) -> bool {
		match &self.stage {
			Stage::Open(open) => !open.owed() && self.held.is_empty(),
			_ => false,
		}
	}

	fn set(&mut self, set: &rooms_application::agents::thread::Set) -> Option<(u64, String)> {
		let session = match &self.stage {
			Stage::Choosing { session, .. } => session.id.clone(),
			Stage::Open(open) => open.session.id.clone(),
			_ => return None,
		};
		self.changing.ask(&mut self.requests, &session, set)
	}
}

/// What [`run::read`] calls as it reads the adapter's lines.
impl Client {
	/// The adapter answered the bot's request `id`.
	pub(super) fn respond(&mut self, id: u64, outcome: Result<Value, Refusal>, out: &mut Exchanged) {
		if let Some(signals) = self.changing.answered(id, &outcome) {
			return out.signals.extend(signals);
		}
		match std::mem::replace(&mut self.stage, Stage::Done) {
			Stage::Starting(waits) if waits == id => self.started(outcome, out),
			Stage::Opening {
				id: waits,
				offers,
				busy,
			} if waits == id => self.opened(outcome, offers, busy, out),
			Stage::Choosing {
				id: waits,
				session,
				busy,
			} if waits == id => match outcome {
				Ok(chosen) => {
					out.signals.extend(reported::settings(&chosen).map(Signal::Thread));
					self.enter(Open::new(session, busy), out);
				}
				Err(refusal) => {
					let (kind, detail) = run::not_chosen(refusal);
					self.fail(kind, detail, out);
				}
			},
			Stage::Open(mut open) if open.inserting.contains(&id) => {
				open.inserting.remove(&id);
				let inserted = outcome.map(|answer| lines::str_at(&answer, "/messageId").map(str::to_owned));
				let dropped = open.dropped;
				if let Ok(Some(message)) = &inserted {
					open.answered(message);
				}
				self.stage = Stage::Open(open);
				match inserted {
					Ok(Some(_)) => self.send(out),
					Ok(None) => {
						let detail = "the adapter inserted a prompt with no message id".to_owned();
						self.fail(FailureKind::Crash, detail, out);
					}
					// A prompt the dropped turn left needs no answer.
					Err(_) if dropped => {}
					Err(refusal) => self.turn_failed(run::refusal_kind(&refusal), refusal.message, out),
				}
			}
			// The session is closed whatever the answer says.
			Stage::Closing(waits) if waits == id => {}
			// An answer to nothing the run waits on changes nothing.
			stage => self.stage = stage,
		}
	}

	/// A `session/update`. Before the session is open, only its state and
	/// the background work it lists count: a resume reports them, and no work
	/// of this run is under way. An update of another session, such as a
	/// subagent's, says nothing about this one.
	pub(super) fn updated(&mut self, params: &Value, out: &mut Exchanged) {
		let Some(update) = params.get("update") else {
			return;
		};
		if lines::str_at(params, "/sessionId") != self.session() {
			return;
		}
		if let Some(change) = reported::update(params) {
			return out.signals.push(Signal::Thread(change));
		}
		let kind = lines::str_at(update, "/sessionUpdate");
		let state = match kind {
			Some("state_update") => {
				self.work.listed(update);
				lines::str_at(update, "/state")
			}
			_ => None,
		};
		match (&mut self.stage, state) {
			(Stage::Opening { busy, .. } | Stage::Choosing { busy, .. }, Some(state)) => {
				*busy = busy_after(state, *busy);
			}
			(Stage::Open(_), Some(state)) => self.reported(state, update, out),
			(Stage::Open(open), None) => {
				let echo = matches!(kind, Some("user_message" | "user_message_chunk"));
				if let (true, Some(message)) = (echo, lines::str_at(update, "/messageId"))
					&& open.note_echo(message)
				{
					self.work.restart();
				}
				out.signals.extend(self.work.read(params));
			}
			_ => {}
		}
	}

	/// The thread ends with `kind`, which answers whatever is held or still
	/// being inserted.
	/// The run ends with `kind`.
	pub(super) fn fail(&mut self, kind: FailureKind, detail: String, out: &mut Exchanged) {
		out.signals.push(Signal::Failure(kind, detail));
		self.held.clear();
		self.stage = Stage::Done;
	}

	/// Apply the permission subject as the tool update the protocol defines.
	pub(super) fn permission_tool(&mut self, tool: &Value) -> Vec<Signal> {
		self.work.call(tool)
	}

	/// The requests the adapter made that wait for an answer.
	pub(super) fn asked(&mut self) -> &mut Asked {
		&mut self.asked
	}
}

#[cfg(test)]
mod tests;
