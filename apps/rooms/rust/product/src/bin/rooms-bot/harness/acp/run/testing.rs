//! What the client's tests share: a run driven through its exchange, one
//! adapter line at a time, and what the lines are about.
use super::{super::v2::Client, Setup};
use crate::bot::harness::{Signal, Thread};
use serde_json::{Value, json};

/// The session an adapter opens.
pub(in crate::bot::harness::acp) const SESSION: &str = "0b6c2b0e-8a8e-4b8e-9f3a-1c2d3e4f5a6b";
/// The session a stored thread names.
pub(in crate::bot::harness::acp) const OLD: &str = "9f0e1d2c-3b4a-4c5d-8e6f-7a8b9c0d1e2f";

/// A resume of `id` in which no member chose a setting.
pub(in crate::bot::harness::acp) fn resume(id: &str) -> crate::bot::harness::Resume {
	crate::bot::harness::Resume {
		id: id.into(),
		chosen: crate::bot::harness::Chosen::default(),
	}
}

/// A fresh run's setup, with a system prompt and no model.
pub(in crate::bot::harness::acp) fn setup() -> Setup {
	Setup {
		rooms: None,
		environment: Vec::new(),
		cwd: "/w".into(),
		resume: None,
		system: "Be brief.".into(),
		model: None,
		effort: None,
		permission: crate::bot::harness::Permission::Full,
		answer_receipts: false,
		check_in: false,
	}
}

/// A run under test.
pub(in crate::bot::harness::acp) struct Run {
	pub(in crate::bot::harness::acp) client: Client,
	/// The session the run's updates name: the one it resumes, or the one a
	/// new session opens.
	session: String,
}

impl Run {
	/// A run opened with the prompt `hello`, and the one line that opens it.
	pub(in crate::bot::harness::acp) fn open(setup: Setup) -> (Self, Value) {
		Self::open_with(setup, false)
	}

	pub(in crate::bot::harness::acp) fn open_shared(setup: Setup) -> (Self, Value) {
		Self::open_with(setup, true)
	}

	fn open_with(setup: Setup, shared: bool) -> (Self, Value) {
		let session = setup
			.resume
			.as_ref()
			.map_or_else(|| SESSION.to_owned(), |resume| resume.id.clone());
		let mut client = Client::new(setup);
		if shared {
			assert!(client.separate_audience());
		}
		let lines = client.open("m1", "hello");
		let [line] = lines.as_slice() else {
			panic!("one line opens a run: {lines:?}");
		};
		(Self { client, session }, parsed(line))
	}

	/// What the client does with one line of the adapter's.
	pub(in crate::bot::harness::acp) fn read(&mut self, line: Value) -> (Vec<Signal>, Vec<Value>) {
		let out = self.client.read(&line.to_string());
		(out.signals, out.lines.iter().map(|line| parsed(line)).collect())
	}

	/// What the client does with the adapter's answer to request `id`.
	pub(in crate::bot::harness::acp) fn respond(&mut self, id: u64, result: Value) -> (Vec<Signal>, Vec<Value>) {
		self.read(json!({"jsonrpc": "2.0", "id": id, "result": result}))
	}

	/// What the client does with the adapter's error for request `id`.
	pub(in crate::bot::harness::acp) fn refuse(
		&mut self,
		id: u64,
		code: i64,
		message: &str,
	) -> (Vec<Signal>, Vec<Value>) {
		self.read(json!({"jsonrpc": "2.0", "id": id, "error": {"code": code, "message": message}}))
	}

	/// What the client does with one `session/update` of the session.
	pub(in crate::bot::harness::acp) fn update(&mut self, update: Value) -> (Vec<Signal>, Vec<Value>) {
		let session = self.session.clone();
		self.update_in(&session, update)
	}

	/// What the client does with one `session/update` of `session`, less the
	/// sign that the agent works, which [`Run::works`] reads.
	pub(in crate::bot::harness::acp) fn update_in(
		&mut self,
		session: &str,
		update: Value,
	) -> (Vec<Signal>, Vec<Value>) {
		let (mut signals, lines) = self.read(json!({"jsonrpc": "2.0", "method": "session/update",
			"params": {"sessionId": session, "update": update}}));
		signals.retain(|signal| *signal != Signal::Working);
		(signals, lines)
	}

	/// Whether one `session/update` of the session shows the agent at work
	/// and nothing else.
	pub(in crate::bot::harness::acp) fn works(&mut self, update: Value) -> bool {
		let session = self.session.clone();
		let (signals, _) = self.read(json!({"jsonrpc": "2.0", "method": "session/update",
			"params": {"sessionId": session, "update": update}}));
		signals == [Signal::Working]
	}

	/// What the client does with a chunk of the answer that names the prompt
	/// `origin` it came from.
	pub(in crate::bot::harness::acp) fn chunk_from(&mut self, origin: &str, message: &str, text: &str) -> Vec<Signal> {
		self.update(from(
			origin,
			json!({"sessionUpdate": "agent_message_chunk", "messageId": message,
			"content": {"type": "text", "text": text}}),
		))
		.0
	}

	/// The lines the client writes when told `text`.
	pub(in crate::bot::harness::acp) fn say(&mut self, text: &str) -> Vec<Value> {
		self.client.say("m2", text).iter().map(|line| parsed(line)).collect()
	}
}

/// A work update or a request's params naming the prompt `origin` it came
/// from, as the built-in adapter sends each one of work a prompt joined.
pub(in crate::bot::harness::acp) fn from(origin: &str, mut work: Value) -> Value {
	super::super::work_origins::name(&mut work, origin);
	work
}

/// One line the client wrote, which ends its line.
pub(in crate::bot::harness::acp) fn parsed(line: &str) -> Value {
	assert!(line.ends_with('\n'), "{line:?}");
	serde_json::from_str(line).unwrap()
}
