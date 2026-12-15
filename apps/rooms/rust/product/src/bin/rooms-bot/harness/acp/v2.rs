//! The bot's side of an ACP version 2 adapter, as an exchange that does no
//! I/O. Version 2 answers a prompt once the prompt is inserted in the
//! conversation, under a message id, and reports the agent's foreground work
//! as a state of its own: `running` while it goes on, then `idle` with the
//! reason it stopped. Words said while the agent works steer it with prompt
//! delivery's `steer` when the adapter advertises steering, and otherwise
//! wait for the work to end. A turn settles once every prompt is answered,
//! the agent's work has ended, whether a prompt joined it or the agent began
//! it, and nothing is held. The next turn prompts the same session, Stop
//! cancels its work with `session/cancel`, and the session closes with
//! `session/close`.
mod audience;
mod open;
mod restore;
mod work;

use super::{
	answer_delivery,
	asked::Asked,
	ceiling::Ceiling,
	handshake::{self, Offers, VERSION},
	reported,
	rpc::{self, Refusal},
	run::{self, Requests, Setup},
	work_origins,
};
use crate::bot::harness::{Exchanged, FailureKind, Signal, Skipped, Thread, lines};
use open::Open;
use restore::{Remembered, Restoring};
use rooms_application::{agents::thread::Change, live::transcript::Answer};
use serde_json::{Value, json};
use std::{collections::VecDeque, ffi::OsString};
use work::Work;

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
	remembered: Remembered,
	answer_receipts: bool,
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
	/// whether the session is busy before it answers, which `busy` keeps,
	/// and may list its commands then, which `listed` keeps.
	Opening {
		id: u64,
		offers: Offers,
		busy: bool,
		listed: bool,
	},
	/// The model, then each setting a member chose, is being set.
	Choosing {
		id: u64,
		session: Session,
		busy: bool,
		restoring: Box<Restoring>,
	},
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
			remembered: Remembered::of(&setup),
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
		if let Err(detail) = handshake::version(&initialized) {
			return self.fail(FailureKind::Declined, detail, out);
		}
		let offers = match Offers::of(&initialized) {
			Ok(offers) => offers,
			Err(detail) => return self.fail(FailureKind::Declined, detail.into(), out),
		};
		if self.shared_audiences() && !work_origins::offered(&initialized) {
			return self.fail(FailureKind::UnsupportedSessionScope, work_origins::NEEDED.into(), out);
		}
		self.answer_receipts = self.setup.answer_receipts && answer_delivery::offered(&initialized);
		let mut params = match self.setup.opening(offers) {
			Ok(params) => params,
			Err((kind, detail)) => return self.fail(kind, detail, out),
		};
		let method = match &self.setup.resume {
			None => "session/new",
			Some(resume) => {
				params["sessionId"] = Value::String(resume.id.clone());
				"session/resume"
			}
		};
		let (id, line) = self.requests.line(method, params);
		out.lines.push(line);
		self.stage = Stage::Opening {
			id,
			offers,
			busy: false,
			listed: false,
		};
	}

	/// The adapter answered the request that opens the session. The commands
	/// the answer names replace those of an earlier process, and an answer
	/// that names none leaves a list the adapter reported while it opened.
	fn opened(
		&mut self,
		outcome: Result<Value, Refusal>,
		offers: Offers,
		busy: bool,
		listed: bool,
		out: &mut Exchanged,
	) {
		let opened = match outcome {
			Ok(opened) => opened,
			Err(refusal) => {
				if refusal.code == rpc::RESOURCE_NOT_FOUND
					&& let Some(resume) = &self.setup.resume
				{
					out.signals.push(Signal::ResumeMissing {
						session: resume.id.clone(),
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
			return self.fail(FailureKind::Crash, handshake::NO_SESSION_ID.into(), out);
		};
		out.signals.push(Signal::Session(id.clone()));
		if self.setup.resume.as_ref().is_some_and(|asked| asked.id != id) {
			return self.fail(FailureKind::Crash, "the adapter opened a different session".into(), out);
		}
		out.signals.extend(reported::settings(&opened).map(Signal::Thread));
		if !listed || opened.get("availableCommands").is_some() {
			out.signals.push(Signal::Thread(reported::opened_commands(&opened)));
		}
		let session = Session { id, offers };
		let restoring = Restoring::new(&opened);
		let Some(model) = self.setup.model.clone() else {
			return self.restore(session, busy, restoring, out);
		};
		match run::model_option(&opened, &model) {
			Err(detail) => self.fail(FailureKind::Declined, detail, out),
			Ok(None) => self.restore(session, busy, restoring, out),
			Ok(Some(config)) => {
				let params = json!({"sessionId": session.id, "configId": config, "type": "id", "value": model});
				let (id, line) = self.requests.line("session/set_config_option", params);
				out.lines.push(line);
				let restoring = Box::new(restoring);
				self.stage = Stage::Choosing {
					id,
					session,
					busy,
					restoring,
				};
			}
		}
	}

	/// The session is open, and what is held is sent.
	fn enter(&mut self, open: Open, out: &mut Exchanged) {
		self.stage = Stage::Open(Box::new(open));
		self.send(out);
	}

	/// Send what is held, oldest first. A prompt to a quiet session starts new
	/// work. Otherwise it steers the work under way with prompt delivery's
	/// `steer` when the adapter advertises it, and waits for that work to end
	/// when it does not. The adapter takes steers in the order they arrive,
	/// and a steer the work ends before taking starts the next work. A prompt
	/// carries no idempotency key: a run tried again runs a new adapter
	/// process, after the work of the last try ended unfinished, so the
	/// prompt is meant to go in again.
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
			if !quiet && !delivery {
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
				self.work.ended();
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
			Stage::Opening { .. } => self.setup.resume.as_ref().map(|resume| resume.id.as_str()),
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
			"info": handshake::info(),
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
			Err(detail) => {
				let mut out = Exchanged::default();
				self.fail(FailureKind::Crash, detail.into(), &mut out);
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
		self.change(set)
	}

	fn withdraw_set(&mut self, request: u64) -> Option<String> {
		self.changing.withdraw(request)
	}
}

/// What [`run::read`] calls as it reads the adapter's lines.
impl Client {
	/// The adapter answered the bot's request `id`.
	pub(super) fn respond(&mut self, id: u64, outcome: Result<Value, Refusal>, out: &mut Exchanged) {
		let remembered = &mut self.remembered;
		if let Some(signals) = self.changing.answered(id, &outcome, |asked, answer| {
			remembered.chose(asked.session, asked.set, answer)
		}) {
			return out.signals.extend(signals);
		}
		match std::mem::replace(&mut self.stage, Stage::Done) {
			Stage::Starting(waits) if waits == id => self.started(outcome, out),
			Stage::Opening {
				id: waits,
				offers,
				busy,
				listed,
			} if waits == id => self.opened(outcome, offers, busy, listed, out),
			Stage::Choosing {
				id: waits,
				session,
				busy,
				restoring,
			} if waits == id => self.chosen(outcome, session, busy, *restoring, out),
			Stage::Open(mut open) if open.inserting.contains(&id) => {
				open.inserting.remove(&id);
				let inserted = outcome.map(|answer| lines::str_at(&answer, "/messageId").map(str::to_owned));
				let dropped = open.dropped;
				if let Ok(Some(message)) = &inserted {
					open.answered(message);
					out.signals.extend(self.remembered.tell(&open.session.id));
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
			if let (Stage::Opening { listed, .. }, Change::Commands(_)) = (&mut self.stage, &change) {
				*listed = true;
			}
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
