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
mod audience;
mod open;
mod work;

use super::{
	answer_delivery,
	asked::Asked,
	ceiling::Ceiling,
	reported,
	rpc::{self, Refusal},
	run::{self, Requests, Setup},
	work_origins,
};
use crate::bot::harness::{Exchanged, FailureKind, Signal, Skipped, Thread, lines};
use open::Open;
use rooms_application::live::transcript::Answer;
use serde_json::{Value, json};
use std::{collections::VecDeque, ffi::OsString};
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
	answer_receipts: bool,
}

/// What the adapter offers, from its answer to `initialize`.
#[derive(Clone, Copy, Debug)]
struct Offers {
	/// Whether a session takes the bot's system prompt.
	system_prompt: bool,
	stdio: bool,
	/// Whether a prompt can steer work under way, by prompt delivery's
	/// `steer`.
	steer: bool,
}

impl Offers {
	fn of(initialized: &Value) -> Self {
		let offered = |pointer: &str| initialized.pointer(pointer).is_some_and(Value::is_object);
		Self {
			system_prompt: offered("/capabilities/session/systemPrompt"),
			stdio: offered("/capabilities/session/mcp/stdio"),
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
	Open(Box<Open>),
	/// `session/close`, by request id, is in flight.
	Closing(u64),
	/// The thread failed, closed, or never started.
	Done,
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
			answer_receipts: false,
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
		if self.shared_audiences() && !work_origins::offered(&initialized) {
			return self.fail(FailureKind::UnsupportedSessionScope, work_origins::NEEDED.into(), out);
		}
		let offers = Offers::of(&initialized);
		self.answer_receipts = self.setup.answer_receipts && answer_delivery::offered(&initialized);
		let mut params = match self.setup.opening(offers.system_prompt, offers.stdio) {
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
				if refusal.code == rpc::RESOURCE_NOT_FOUND
					&& let Some(session) = self.setup.resume.clone()
				{
					out.signals.push(Signal::ResumeMissing {
						session,
						detail: refusal.message,
					});
					self.held.clear();
					self.stage = Stage::Done;
					return;
				}
				let (kind, detail) = self.setup.not_opened(refusal, out);
				return self.fail(kind, detail, out);
			}
		};
		let Some(id) = self.setup.session_id(&opened) else {
			return self.fail(
				FailureKind::Crash,
				"the adapter opened a session with no id".into(),
				out,
			);
		};
		out.signals.push(Signal::Session(id.clone()));
		if self.setup.resume.as_ref().is_some_and(|asked| asked != &id) {
			return self.fail(FailureKind::Crash, "the adapter opened a different session".into(), out);
		}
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
		self.stage = Stage::Open(Box::new(open));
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
			// Shared work starts after unrelated foreground goes idle. Keep one
			// insertion awaiting its reply so candidate echoes have one owner.
			if self.work.separate_audiences
				&& (open.foreground_is_unrelated() || !open.inserting.is_empty() || open.has_deferred())
			{
				return;
			}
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
				if !self.work.separate_audiences {
					self.send(out);
				}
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
		if open.drop_turn(self.work.separate_audiences) {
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
	fn carry_environment(&mut self, environment: &[(OsString, OsString)]) {
		self.setup.environment = environment.to_vec();
	}

	fn separate_audience(&mut self) -> bool {
		self.work.separate_audience()
	}

	fn waiting_for_agent(&self) -> bool {
		self.work.separate_audiences
			&& !self.held.is_empty()
			&& matches!(&self.stage, Stage::Open(open) if open.foreground_is_unrelated())
	}

	/// The runner's names for messages are its own: version 2 names a message
	/// once the adapter inserts it.
	fn open(&mut self, _id: &str, prompt: &str) -> Vec<String> {
		// An empty prompt opens the session and asks it nothing.
		if !prompt.is_empty() {
			self.held.push_back(prompt.to_owned());
		}
		let mut params = json!({
			"protocolVersion": VERSION,
			"info": run::info(),
			"capabilities": {"elicitation": {"form": {}}},
		});
		if self.setup.answer_receipts {
			answer_delivery::offer(&mut params);
		}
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

	fn read(&mut self, line: &str) -> Exchanged {
		let parsed = lines::parse(line);
		let deferred = match (&mut self.stage, &parsed) {
			(Stage::Open(open), Some(frame)) if self.work.separate_audiences => open.defer_audience(line, frame),
			_ => Ok(false),
		};
		let mut out = match deferred {
			Ok(true) => Exchanged::default(),
			Ok(false) => self.read_now(line, parsed),
			Err(()) => {
				let mut out = Exchanged::default();
				self.fail(
					FailureKind::Crash,
					"too many updates before the adapter confirmed the prompt".into(),
					&mut out,
				);
				return out;
			}
		};
		if let Stage::Open(open) = &mut self.stage
			&& open.ready_to_replay()
		{
			let deferred = open.deferred();
			self.replay(deferred, &mut out);
		}
		// Shared state and insertion replies can release another prompt after
		// all deferred frames have been applied in the provider's order.
		if self.work.separate_audiences {
			self.send(&mut out);
		}
		out
	}

	fn skipped(&mut self, skipped: &Skipped) -> Exchanged {
		run::skipped(self, skipped)
	}

	fn settled(&self) -> bool {
		match &self.stage {
			Stage::Open(open) => {
				self.held.is_empty()
					&& (open.quiet() || self.work.separate_audiences && open.dropped && open.foreground_is_unrelated())
			}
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
		let cancel = open
			.drop_turn(self.work.separate_audiences)
			.then(|| cancel(&open.session));
		let deferred = open.deferred();
		let mut out = self.asked.cancel();
		out.lines.splice(0..0, cancel);
		self.replay(deferred, &mut out);
		Some(out)
	}

	fn answer(&mut self, key: &str, answer: Option<Answer>) -> Exchanged {
		self.asked.answer(key, answer)
	}

	fn reported_answer(&mut self, key: &str, answer: Option<Answer>) -> (Exchanged, Option<u64>) {
		let receipt = if self.answer_receipts { key.parse().ok() } else { None };
		(self.asked.reported_answer(key, answer, receipt), receipt)
	}

	fn provider_answer_receipts(&self) -> bool {
		self.setup.answer_receipts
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

	fn withdraw_set(&mut self, request: u64) -> Option<String> {
		self.changing.withdraw(request)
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
					Ok(Some(_)) if !self.work.separate_audiences => self.send(out),
					Ok(Some(_)) => {}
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
		match (lines::str_at(params, "/sessionId"), self.session()) {
			(Some(named), Some(open)) if named == open => {}
			_ => return,
		}
		if let Some(change) = reported::update(params) {
			return out.signals.push(Signal::Thread(change));
		}
		let kind = lines::str_at(update, "/sessionUpdate");
		// State describes the aggregate session. The provider still owes
		// these lifecycle transitions when turn-scoped work is withheld.
		let state = match kind {
			Some("state_update") => {
				let resumed = matches!(self.stage, Stage::Opening { .. } | Stage::Choosing { .. });
				if let Err(limit) = self.work.listed(update, resumed) {
					return self.audience_exhausted(limit, out);
				}
				lines::str_at(update, "/state")
			}
			_ => None,
		};
		match (&mut self.stage, state) {
			(Stage::Opening { busy, .. } | Stage::Choosing { busy, .. }, Some(state)) => {
				*busy = busy_after(state, *busy);
			}
			(Stage::Opening { .. } | Stage::Choosing { .. }, None) => {
				if self.work.separate_audiences
					&& let Err(limit) = self.work.quarantine(update)
				{
					self.audience_exhausted(limit, out);
				}
			}
			(Stage::Open(_), Some(state)) => self.reported(state, update, out),
			(Stage::Open(open), None) => {
				// The ACP insertion response and echo agree by message ID.
				// An optional work-origin tag cannot replace that handshake.
				let echo = matches!(kind, Some("user_message" | "user_message_chunk"));
				let allow_unanswered = !self.work.separate_audiences;
				if let (true, Some(message)) = (echo, lines::str_at(update, "/messageId"))
					&& open.note_echo(message, allow_unanswered)
				{
					self.work.restart();
				}
				match audience::project(open, &mut self.work, params, update) {
					Ok(signals) => out.signals.extend(signals),
					Err(limit) => self.audience_exhausted(limit, out),
				}
			}
			_ => {}
		}
	}

	fn audience_exhausted(&mut self, limit: work::AudienceLimit, out: &mut Exchanged) {
		self.fail(FailureKind::Crash, limit.detail().into(), out);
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
	pub(super) fn permission_tool(&mut self, tool: &Value, out: &mut Exchanged) -> bool {
		match self.work.call(tool) {
			Ok(signals) => {
				out.signals.extend(signals);
				true
			}
			Err(limit) => {
				self.audience_exhausted(limit, out);
				false
			}
		}
	}

	/// The requests the adapter made that wait for an answer.
	pub(super) fn asked(&mut self) -> &mut Asked {
		&mut self.asked
	}
}

#[cfg(test)]
mod tests;
