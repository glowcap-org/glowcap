//! A resumed session takes back the settings a member chose in it. Each
//! remembered choice waits to be taken back, is held by the session, or
//! waits for a turn to say the session could not take it back. After the
//! operator's defaults and before the first prompt, each waiting choice goes to
//! the adapter in the order a member last chose it, and each waits for the
//! answer to the one before, so a setting listed only after an earlier
//! change is listed by the time its own change goes. The session skips a
//! value it already holds or no longer offers. The first turn says which
//! choices the session could not take back and forgets them, and a member's
//! own accepted choice of a setting replaces the remembered one in any phase.
//! A held choice stops standing once the session's settings show another
//! value for it, whoever changed it, and a choice whose change was in flight
//! when the adapter's process ended is forgotten, since it may be what ended
//! it.
use super::{
	super::{
		reported,
		rpc::Refusal,
		run::{self, Setup},
	},
	Client, Open, Session, Stage,
};
use crate::bot::harness::{Act, Chosen, Ending, Exchanged, FailureKind, Signal, Step, chosen, lines};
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
	pub(super) fn standing(&self, session: String) -> Signal {
		Signal::Chosen {
			session,
			chosen: self.chosen(),
		}
	}

	/// The agent accepted `set` in `session` and answered `answer`: the
	/// choices as they now stand, when they changed.
	pub(super) fn chose(&mut self, session: String, set: Set, answer: &Value) -> Option<Signal> {
		let before = self.chosen();
		self.overridden(answer);
		self.hold(set);
		(self.chosen() != before).then(|| self.standing(session))
	}

	/// `session` named every one of its settings in `named`, an answer or a
	/// `config_option_update`: the choices as they now stand, when that
	/// changed them.
	pub(super) fn named(&mut self, session: &str, named: &Value) -> Option<Signal> {
		let before = self.chosen();
		self.overridden(named);
		(self.chosen() != before).then(|| self.standing(session.to_owned()))
	}

	/// A held choice the settings `named` lists no longer show as current
	/// no longer stands, because the agent changed or withdrew its setting,
	/// so a later start leaves that setting where the session puts it. A list
	/// that names no settings changes nothing, and a choice the session does
	/// not hold yet is not the agent's to change.
	fn overridden(&mut self, named: &Value) {
		let Some(options) = named.get("configOptions").and_then(Value::as_array) else {
			return;
		};
		self.choices.retain(|remembering| {
			let current = || {
				let setting = options
					.iter()
					.find(|option| lines::str_at(option, "/configId") == Some(&remembering.set.id));
				let value = reported::value(&remembering.set.value);
				setting.and_then(|setting| run::needs_change(setting, &value)) == Some(false)
			};
			!matches!(remembering.phase, Phase::Held) || current()
		});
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
	/// An operator default.
	Default,
	/// A member's remembered choice.
	Chosen(Set),
}

impl Restoring {
	/// Start with the settings the adapter returned when opening the session.
	pub(super) fn new(opened: &Value) -> Self {
		Self {
			putting: Putting::Default,
			options: opened.get("configOptions").cloned().unwrap_or(Value::Null),
		}
	}

	/// The adapter named the session's settings again, in an answer or an
	/// update `named`.
	pub(super) fn named(&mut self, named: &Value) {
		if let Some(options) = named.get("configOptions") {
			self.options = options.clone();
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
	/// refusal for a missing sign-in fails the run, whatever the change set,
	/// and a remembered choice stays stored for the next start. Otherwise a
	/// default the session cannot use fails the run, and a remembered choice it
	/// refuses waits for a turn to tell it.
	pub(super) fn restored(
		&mut self,
		outcome: Result<Value, Refusal>,
		session: Session,
		busy: bool,
		mut restoring: Restoring,
		out: &mut Exchanged,
	) {
		match (std::mem::replace(&mut restoring.putting, Putting::Default), outcome) {
			(putting, Ok(answer)) => {
				out.signals.extend(reported::settings(&answer).map(Signal::Thread));
				out.signals.extend(self.remembered.named(&session.id, &answer));
				restoring.named(&answer);
				if let Putting::Chosen(set) = putting {
					self.remembered.now(&set, Phase::Held);
				}
			}
			(putting, Err(refusal)) => match (putting, run::not_chosen(refusal)) {
				(Putting::Chosen(set), (kind, _)) if kind != FailureKind::SignIn => self.unrestored(&restoring, &set),
				(_, (kind, detail)) => return self.fail(kind, detail, out),
			},
		}
		self.restore(session, busy, restoring, out);
	}

	/// The adapter's process ended. A remembered choice whose change was in
	/// flight may be what ended it, so no later start sends it: the session
	/// forgets it, and the log says why. A member can choose it again.
	pub(super) fn restoring_ended(&mut self) -> Ending {
		let Stage::Choosing { session, restoring, .. } = &self.stage else {
			return Ending::default();
		};
		let Putting::Chosen(set) = &restoring.putting else {
			return Ending::default();
		};
		let (id, set) = (session.id.clone(), set.clone());
		self.stage = Stage::Done;
		self.remembered.choices.retain(|remembering| remembering.set != set);
		Ending {
			logged: vec![format!(
				"session {id}: the agent stopped while taking back {}, so the bot no longer sets it",
				chosen::logged(&set)
			)],
			signals: vec![self.remembered.standing(id)],
		}
	}

	/// Take back the next remembered choice the session does not already
	/// hold, or open the session once none is left.
	pub(super) fn restore(&mut self, session: Session, busy: bool, mut restoring: Restoring, out: &mut Exchanged) {
		// A model change can replace the entire effort menu. Only read
		// the next option after the previous change has answered.
		while let Some((category, name, choice)) = self
			.setup
			.model
			.take()
			.map(|v| ("model", "model", v))
			.or_else(|| self.setup.effort.take().map(|v| ("thought_level", "effort", v)))
		{
			let value = Value::String(choice);
			let config = match run::selection(&restoring.options, category, name, &value) {
				Ok(None) => continue,
				Ok(Some(config)) => config,
				Err(detail) => return self.fail(FailureKind::Declined, detail, out),
			};
			let params = reported::set_config_option(&session.id, config, &value);
			return self.choose(session, busy, restoring, params, out);
		}
		while let Some(set) = self.remembered.waiting() {
			let value = reported::value(&set.value);
			match restoring
				.setting(&set)
				.and_then(|setting| run::needs_change(setting, &value))
			{
				Some(false) => self.remembered.now(&set, Phase::Held),
				Some(true) => {
					let params = reported::set_config_option(&session.id, &set.id, &value);
					restoring.putting = Putting::Chosen(set);
					return self.choose(session, busy, restoring, params, out);
				}
				None => self.unrestored(&restoring, &set),
			}
		}
		self.enter(Open::new(session, busy), out);
	}

	fn choose(&mut self, session: Session, busy: bool, restoring: Restoring, params: Value, out: &mut Exchanged) {
		let (id, line) = self.requests.line("session/set_config_option", params);
		out.lines.push(line);
		self.stage = Stage::Choosing {
			id,
			session,
			busy,
			restoring: Box::new(restoring),
		};
	}

	/// The session could not take `set` back. The next turn says so in the
	/// words the session uses for it.
	fn unrestored(&mut self, restoring: &Restoring, set: &Set) {
		let setting = restoring.setting(set);
		let name = setting.and_then(|setting| lines::str_at(setting, "/name"));
		let value = match &set.value {
			SetValue::Choice(value) => setting.and_then(|setting| choice_name(setting, value)).unwrap_or(value),
			SetValue::Toggle(on) => chosen::toggle_word(*on),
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
