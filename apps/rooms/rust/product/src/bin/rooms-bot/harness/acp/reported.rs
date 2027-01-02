//! What an adapter reports of its thread rather than of a turn: its settings,
//! the commands it offers, and how much of its context it uses, as changes
//! to the thread the bot hosts. An item the bot cannot read is skipped, as the protocol skips one its own
//! reader cannot, and the thread refuses a list past its bounds whole.
//!
//! A reader changes a setting through `session/set_config_option`, whose
//! answer names every setting as it then stands. An adapter that refuses
//! the change leaves the settings as they were.
use super::{
	super::{Signal, lines::str_at},
	rpc::{self, Refusal},
	run::Requests,
};
use rooms_application::agents::thread::{
	Change, Choice, Command, Context, Set, SetValue, Setting, Value as SettingValue,
};
use rooms_application::fields::SafeInteger;
use serde_json::{Value, json};
use std::collections::{BTreeMap, VecDeque};

/// The params of `session/set_config_option` that set `config` of `session`
/// to `value`, tagged with the value's kind: `boolean` for a toggle, and `id`
/// for a choice.
pub(crate) fn set_config_option(session: &str, config: &str, value: &Value) -> Value {
	let tag = if value.is_boolean() { "boolean" } else { "id" };
	json!({"sessionId": session, "configId": config, "type": tag, "value": value})
}

/// The value a change gives, as ACP carries it.
pub(super) fn value(value: &SetValue) -> Value {
	match value {
		SetValue::Choice(value) => json!(value),
		SetValue::Toggle(on) => json!(on),
	}
}

/// The most setting changes that wait for the adapter's answer. A change past
/// it is refused before it is asked.
const MAX_CHANGING: usize = 8;

/// A setting change asked of the adapter: the session it was asked of and
/// what it sets. The session is the one asked, whatever stage the run is in
/// when the answer comes.
pub(super) struct Requested {
	pub(super) session: String,
	pub(super) set: Set,
}

/// The setting changes asked of the adapter, by request id: those that wait
/// for its answer, and the last few the caller stopped waiting for, which the
/// adapter may still answer.
#[derive(Default)]
pub(super) struct Changing {
	waiting: BTreeMap<u64, Requested>,
	withdrawn: VecDeque<(u64, Requested)>,
}

impl Changing {
	/// The line that asks the adapter to change a setting of `session`, with
	/// its request id, or none while [`MAX_CHANGING`] wait. The change is
	/// tagged with its kind.
	pub(super) fn ask(&mut self, requests: &mut Requests, session: &str, set: &Set) -> Option<(u64, String)> {
		if self.waiting.len() == MAX_CHANGING {
			return None;
		}
		let params = set_config_option(session, &set.id, &value(&set.value));
		let (id, line) = requests.line("session/set_config_option", params);
		let requested = Requested {
			session: session.to_owned(),
			set: set.clone(),
		};
		self.waiting.insert(id, requested);
		Some((id, line))
	}

	/// The line that tells the adapter a caller stopped waiting for the change
	/// `id`, or none when it is not waiting. The caller's place is free at
	/// once, and the notice is advisory: the adapter may answer the change
	/// anyway, and the settings that answer names still apply. The id is
	/// remembered, as many as [`MAX_CHANGING`] of them, so that answer is
	/// read.
	pub(super) fn withdraw(&mut self, id: u64) -> Option<String> {
		let requested = self.waiting.remove(&id)?;
		self.withdrawn.push_back((id, requested));
		if self.withdrawn.len() > MAX_CHANGING {
			self.withdrawn.pop_front();
		}
		Some(rpc::notification("$/cancel_request", json!({"requestId": id})))
	}

	/// Whether `id` answers a change: the settings a made change names, what
	/// `made` says of the change and the adapter's answer, then the answer
	/// itself. A change counts as made whether or not its caller still waits.
	pub(super) fn answered(
		&mut self,
		id: u64,
		outcome: &Result<Value, Refusal>,
		made: impl FnOnce(Requested, &Value) -> Option<Signal>,
	) -> Option<Vec<Signal>> {
		let (requested, waited) = match self.waiting.remove(&id) {
			Some(requested) => (requested, true),
			None => {
				let at = self.withdrawn.iter().position(|(withdrawn, _)| *withdrawn == id)?;
				(self.withdrawn.remove(at)?.1, false)
			}
		};
		let settings = outcome.as_ref().ok().and_then(settings);
		let mut signals: Vec<_> = settings.into_iter().map(Signal::Thread).collect();
		if let Ok(answer) = outcome {
			signals.extend(made(requested, answer));
		}
		if !waited {
			// Nobody waits for the answer to a withdrawn change.
			return Some(signals);
		}
		signals.push(Signal::SetAnswer {
			request: id,
			outcome: outcome.as_ref().map(|_| ()).map_err(|refusal| refusal.message.clone()),
		});
		Some(signals)
	}
}

#[cfg(test)]
mod tests;

/// One adapter session's context window. ACP sends patches. Only a
/// complete pair can be shown, and clearing either number hides the meter.
#[derive(Clone, Copy, Default)]
pub(super) struct Usage {
	used: Option<SafeInteger>,
	size: Option<SafeInteger>,
}

impl Usage {
	fn patch(&mut self, update: &Value) -> Option<Change> {
		// Validate the whole patch before replacing either counter.
		let mut next = *self;
		let mut reported = false;
		for (name, field) in [("used", &mut next.used), ("size", &mut next.size)] {
			let Some(value) = update.get(name) else { continue };
			reported = true;
			*field = match value {
				Value::Null => None,
				number => Some(SafeInteger::new(number.as_u64()?)?),
			};
		}
		if !reported {
			return None;
		}
		*self = next;
		Some(Change::Context(next.used.zip(next.size).map(|(used, size)| Context {
			used: used.get(),
			size: size.get(),
		})))
	}
}

/// The change a `session/update` makes to the thread, or none when it is
/// about the turn.
pub(super) fn update(params: &Value, usage: &mut Usage) -> Option<Change> {
	let update = params.get("update")?;
	match str_at(update, "/sessionUpdate")? {
		"config_option_update" => settings(update),
		"available_commands_update" => Some(commands(update.get("availableCommands")?.as_array()?)),
		"usage_update" => usage.patch(update),
		_ => None,
	}
}

/// The commands the answer that opens or resumes a session offers, which
/// are none when it names none.
pub(super) fn opened_commands(answer: &Value) -> Change {
	let offered = answer.get("availableCommands").and_then(Value::as_array);
	commands(offered.map_or(&[], Vec::as_slice))
}

/// Every command `offered` lists, as ACP's `availableCommands` lists them.
/// An item the thread would not hold is skipped, as one this cannot read
/// is, so one long description hides only its own command.
fn commands(offered: &[Value]) -> Change {
	Change::Commands(
		offered
			.iter()
			.filter_map(command)
			.filter(|command| command.check().is_ok())
			.collect(),
	)
}

/// The settings an answer that carries `configOptions` names: one that
/// opens a session or one that changes a setting.
pub(super) fn settings(answer: &Value) -> Option<Change> {
	let options = answer.get("configOptions")?.as_array()?;
	Some(Change::Settings(
		options
			.iter()
			.filter_map(setting)
			.filter(|setting| setting.check().is_ok())
			.collect(),
	))
}

fn setting(option: &Value) -> Option<Setting> {
	let value = match str_at(option, "/type")? {
		"boolean" => SettingValue::Toggle(option.get("currentValue")?.as_bool()?),
		"select" => {
			let mut choices = Vec::new();
			for value in option.get("options")?.as_array()? {
				match value.get("options").and_then(Value::as_array) {
					Some(grouped) => {
						let group = str_at(value, "/name")?;
						choices.extend(grouped.iter().filter_map(|value| choice(value, Some(group))));
					}
					None => choices.extend(choice(value, None)),
				}
			}
			SettingValue::Choice {
				current: str_at(option, "/currentValue")?.to_owned(),
				choices,
			}
		}
		_ => return None,
	};
	Some(Setting {
		id: str_at(option, "/configId")?.to_owned(),
		name: str_at(option, "/name")?.to_owned(),
		value,
	})
}

fn choice(value: &Value, group: Option<&str>) -> Option<Choice> {
	Some(Choice {
		value: str_at(value, "/value")?.to_owned(),
		name: str_at(value, "/name")?.to_owned(),
		group: group.map(str::to_owned),
	})
}

/// One command. A kind other than `command` is one the pinned version does
/// not define, so it is left out.
fn command(offered: &Value) -> Option<Command> {
	if str_at(offered, "/type").is_some_and(|tag| tag != "command") {
		return None;
	}
	Some(Command {
		name: str_at(offered, "/name")?.to_owned(),
		description: str_at(offered, "/description")?.to_owned(),
		hint: str_at(offered, "/input/hint").map(str::to_owned),
	})
}
