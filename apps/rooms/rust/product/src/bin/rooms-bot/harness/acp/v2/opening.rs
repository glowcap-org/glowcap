//! How a run opens its session: `initialize`, then `session/new` or
//! `session/resume`, then the operator's model, after which the restore
//! takes back what members chose.
use super::{
	super::{
		answer_delivery,
		handshake::{self, Offers},
		reported,
		rpc::{self, Refusal},
		run,
	},
	Client, Session, Stage,
	restore::Restoring,
	work_origins,
};
use crate::bot::harness::{Exchanged, FailureKind, Signal};
use serde_json::{Value, json};

impl Client {
	/// The adapter answered `initialize`. The run opens its session as the
	/// adapter's offers allow, or fails when it cannot.
	pub(super) fn started(&mut self, outcome: Result<Value, Refusal>, out: &mut Exchanged) {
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
	pub(super) fn opened(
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
}
