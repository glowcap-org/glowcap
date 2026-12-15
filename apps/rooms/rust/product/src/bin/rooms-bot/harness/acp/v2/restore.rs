//! A resumed session takes back the settings a member chose in it. Each
//! remembered choice waits to be taken back, is held by the session, or
//! waits for a turn to say the session could not take it back. After the
//! operator's model and before the first prompt, each waiting choice goes to
//! the adapter in the order a member last chose it, and each waits for the
//! answer to the one before, so a setting listed only after an earlier
//! change is listed by the time its own change goes. The session skips a
//! value it already holds or no longer offers. The first turn says which
//! choices the session could not take back and forgets them, and a member's
//! own accepted choice of a setting replaces the remembered one in any phase.
use super::{
	super::{
		reported,
		rpc::Refusal,
		run::{self, Setup},
	},
	Client, Open, Session, Stage,
};
use crate::bot::harness::{Act, Chosen, Exchanged, Signal, Step, lines};
use rooms_application::agents::thread::{Set, SetValue};
use serde_json::Value;

/// A member's choices in the session while its process lives, each in its
/// phase, in the order a member last chose them. What the bot stores is
/// every one of them, so a choice the session has not taken back stays
/// stored for the next start.
pub(super) struct Remembered {
	choices: Vec<Remembering>,
}

struct Remembering {
	set: Set,
	phase: Phase,
}

enum Phase {
	/// To be taken back before the first prompt.
	Waiting,
	/// A member asked for another value of its setting while it waited, so
	/// this process does not take it back.
	Passed,
	/// The session holds it.
	Held,
	/// The session could not take it back. The next turn says so in the
	/// names the session gave its setting and value, and it is forgotten.
	Untold { setting: String, value: String },
}

impl Remembered {
	pub(super) fn of(setup: &Setup) -> Self {
		let chosen = setup.resume.as_ref().map(|resume| resume.chosen.iter());
		let choices = chosen.into_iter().flatten().map(|set| Remembering {
			set: set.clone(),
			phase: Phase::Waiting,
		});
		Self {
			choices: choices.collect(),
		}
	}

	/// The choices as the bot stores them.
	fn chosen(&self) -> Chosen {
		let mut chosen = Chosen::default();
		for remembering in &self.choices {
			chosen.chose(remembering.set.clone());
		}
		chosen
	}

	/// The choices as they now stand, for the bot to keep with `session`.
	fn standing(&self, session: String) -> Signal {
		Signal::Chosen {
			session,
			chosen: self.chosen(),
		}
	}

	/// The agent accepted `set` in `session` and answered `answer`: the
	/// choices as they now stand, when they changed. A held choice the
	/// answer no longer holds, because the agent changed or withdrew its
	/// setting along with this one, no longer stands. An answer that names no
	/// settings changes no other choice, and a choice the session does not
	/// hold yet is not the agent's to change.
	pub(super) fn chose(&mut self, session: String, set: Set, answer: &Value) -> Option<Signal> {
		let before = self.chosen();
		if let Some(options) = answer.get("configOptions").and_then(Value::as_array) {
			self.choices.retain(|remembering| {
				let setting = options
					.iter()
					.find(|option| lines::str_at(option, "/configId") == Some(&remembering.set.id));
				let current = || {
					let value = reported::value(&remembering.set.value);
					setting.and_then(|setting| run::needs_change(setting, &value)) == Some(false)
				};
				!matches!(remembering.phase, Phase::Held) || current()
			});
		}
		self.hold(set);
		(self.chosen() != before).then(|| self.standing(session))
	}

	/// The session holds `set`, a member's choice, which replaces any earlier
	/// choice of its setting within the bounds of what a thread shows.
	fn hold(&mut self, set: Set) {
		let mut chosen = self.chosen();
		chosen.chose(set.clone());
		if !chosen.iter().any(|kept| *kept == set) {
			return;
		}
		self.choices
			.retain(|remembering| remembering.set.id != set.id && chosen.iter().any(|kept| *kept == remembering.set));
		self.choices.push(Remembering {
			set,
			phase: Phase::Held,
		});
	}

	/// The next choice to take back, oldest first.
	fn waiting(&self) -> Option<Set> {
		let mut waiting = self
			.choices
			.iter()
			.filter(|remembering| matches!(remembering.phase, Phase::Waiting));
		waiting.next().map(|remembering| remembering.set.clone())
	}

	/// Move the remembered choice `set` to `phase`, unless a member's
	/// choice already replaced it.
	fn now(&mut self, set: &Set, phase: Phase) {
		if let Some(remembering) = self.choices.iter_mut().find(|remembering| remembering.set == *set) {
			remembering.phase = phase;
		}
	}

	/// A member asked for a value of `id` while its remembered choice waits.
	fn pass(&mut self, id: &str) {
		let waiting = self.choices.iter_mut().find(|remembering| remembering.set.id == id);
		if let Some(remembering) = waiting.filter(|remembering| matches!(remembering.phase, Phase::Waiting)) {
			remembering.phase = Phase::Passed;
		}
	}

	/// The adapter took a prompt of `session`, whose turn tells the room each
	/// choice the session could not take back, and forgets it.
	pub(super) fn tell(&mut self, session: &str) -> Vec<Signal> {
		let mut said = Vec::new();
		self.choices.retain_mut(|remembering| match &mut remembering.phase {
			Phase::Untold { setting, value } => {
				let setting = std::mem::take(setting);
				let value = std::mem::take(value);
				said.push(Signal::Step(Step::of(Act::Unrestored { setting, value })));
				false
			}
			_ => true,
		});
		if !said.is_empty() {
			said.push(self.standing(session.to_owned()));
		}
		said
	}
}

/// What the opening puts in place before the first prompt.
pub(super) struct Restoring {
	/// What the change in flight sets.
	putting: Putting,
	/// The session's settings as the adapter last named them.
	options: Value,
}

/// What a change made while the session opens sets.
enum Putting {
	/// The operator's model.
	Model,
	/// A member's remembered choice.
	Chosen(Set),
}

impl Restoring {
	/// The settings the session opened with, starting from the operator's
	/// model.
	pub(super) fn new(opened: &Value) -> Self {
		Self {
			putting: Putting::Model,
			options: opened.get("configOptions").cloned().unwrap_or(Value::Null),
		}
	}

	/// The setting `set` names, as the adapter last named it.
	fn setting(&self, set: &Set) -> Option<&Value> {
		let options = self.options.as_array()?;
		options
			.iter()
			.find(|option| lines::str_at(option, "/configId") == Some(&set.id))
	}
}

impl Client {
	/// The adapter answered the change in flight while the session opens. A
	/// model the session cannot run fails the run, and a remembered choice
	/// it refuses waits for a turn to tell it.
	pub(super) fn chosen(
		&mut self,
		outcome: Result<Value, Refusal>,
		session: Session,
		busy: bool,
		mut restoring: Restoring,
		out: &mut Exchanged,
	) {
		match (std::mem::replace(&mut restoring.putting, Putting::Model), outcome) {
			(putting, Ok(answer)) => {
				out.signals.extend(reported::settings(&answer).map(Signal::Thread));
				if let Some(options) = answer.get("configOptions") {
					restoring.options = options.clone();
				}
				if let Putting::Chosen(set) = putting {
					self.remembered.now(&set, Phase::Held);
				}
			}
			(Putting::Model, Err(refusal)) => {
				let (kind, detail) = run::not_chosen(refusal);
				return self.fail(kind, detail, out);
			}
			(Putting::Chosen(set), Err(_)) => self.unrestored(&restoring, &set),
		}
		self.restore(session, busy, restoring, out);
	}

	/// Take back the next remembered choice the session does not already
	/// hold, or open the session once none is left.
	pub(super) fn restore(&mut self, session: Session, busy: bool, mut restoring: Restoring, out: &mut Exchanged) {
		while let Some(set) = self.remembered.waiting() {
			let value = reported::value(&set.value);
			match restoring
				.setting(&set)
				.and_then(|setting| run::needs_change(setting, &value))
			{
				Some(false) => self.remembered.now(&set, Phase::Held),
				Some(true) => {
					let params = reported::set_config_option(&session.id, &set.id, &value);
					let (id, line) = self.requests.line("session/set_config_option", params);
					out.lines.push(line);
					restoring.putting = Putting::Chosen(set);
					self.stage = Stage::Choosing {
						id,
						session,
						busy,
						restoring: Box::new(restoring),
					};
					return;
				}
				None => self.unrestored(&restoring, &set),
			}
		}
		self.enter(Open::new(session, busy), out);
	}

	/// The session could not take `set` back. The next turn says so in the
	/// words the session uses for it.
	fn unrestored(&mut self, restoring: &Restoring, set: &Set) {
		let setting = restoring.setting(set);
		let name = setting.and_then(|setting| lines::str_at(setting, "/name"));
		let value = match &set.value {
			SetValue::Choice(value) => setting.and_then(|setting| choice_name(setting, value)).unwrap_or(value),
			SetValue::Toggle(true) => "on",
			SetValue::Toggle(false) => "off",
		};
		let untold = Phase::Untold {
			setting: name.unwrap_or(&set.id).to_owned(),
			value: value.to_owned(),
		};
		self.remembered.now(set, untold);
	}

	/// Ask the adapter to change a setting as a member asks. A remembered
	/// choice of the same setting still waiting is not taken back in this
	/// process. If the adapter refuses the member's change, the session
	/// keeps the value it opened with and the bot still stores the
	/// remembered choice, so the next start takes it back.
	pub(super) fn change(&mut self, set: &Set) -> Option<(u64, String)> {
		let session = match &self.stage {
			Stage::Choosing { session, .. } => &session.id,
			Stage::Open(open) => &open.session.id,
			_ => return None,
		};
		let asked = self.changing.ask(&mut self.requests, session, set)?;
		self.remembered.pass(&set.id);
		Some(asked)
	}
}

/// The name `setting` gives its choice `value`.
fn choice_name<'a>(setting: &'a Value, value: &str) -> Option<&'a str> {
	run::choices(setting)
		.find(|choice| lines::str_at(choice, "/value") == Some(value))
		.and_then(|choice| lines::str_at(choice, "/name"))
}
