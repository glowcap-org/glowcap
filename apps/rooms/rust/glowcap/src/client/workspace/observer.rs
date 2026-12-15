//! One effect receipt observed through its original source and canonical
//! intent. A submitted command and a recovered receipt borrow the same four
//! fields, so they ask the receipt the same questions in one place. Only the
//! sentence naming a silent receipt differs between them.
use super::results::effect_result;
use super::{Caller, Deadline, EffectStatus, Error, Release};
use glowcap::{Argument, Ref, loam};
use rooms_application::{content::session::local, session::command::Route};

/// Whether `canonical` is the intent of a local command, as
/// `local::recognizes` decides from its name. Admission settles such a
/// command's receipt with result `null` and nothing retained, so its sender
/// already holds the whole answer once it reads `committed`. A command's
/// intent is the array `[operation, base, name, arguments]`. An upload or a
/// bridge intent is an object and names no local command.
pub(super) fn local(canonical: &str) -> bool {
	use serde::de::IgnoredAny;
	serde_json::from_str::<(IgnoredAny, IgnoredAny, String, IgnoredAny)>(canonical)
		.ok()
		.and_then(|(_, _, name, _)| Route::parse(&name))
		.is_some_and(local::recognizes)
}

pub(super) struct EffectObserver<'a, D> {
	pub caller: &'a Caller<D>,
	pub source: &'a Ref,
	pub operation: &'a str,
	pub canonical: &'a str,
}
impl<D: Deadline> EffectObserver<'_, D> {
	pub async fn adopted(&self) -> Result<bool, Error> {
		let reply = self
			.caller
			.call(
				self.source,
				"effect-adopted",
				&[self.operation.into()],
				"the original adoption did not answer",
			)
			.await?;
		match reply {
			Argument::Boolean(value) => Ok(value),
			_ => Err(loam::refusal("invalid adoption status").into()),
		}
	}
	pub async fn status(&self, unanswered: &'static str) -> Result<EffectStatus, Error> {
		let reply = self
			.caller
			.call(
				self.source,
				"effect-status",
				&[self.operation.into(), self.source.clone().into()],
				unanswered,
			)
			.await?;
		EffectStatus::read(&reply)
	}
	/// Wait on the original receipt and its live worker without dispatching.
	pub async fn receive(&self) -> Result<EffectStatus, Error> {
		let value = self
			.caller
			.call(
				self.source,
				"effect-reader",
				&[self.operation.into(), self.canonical.into()],
				"the original receipt observer did not answer",
			)
			.await?;
		let reader = Ref::try_from(&value).map_err(|_| loam::refusal("effect observer capability required"))?;
		EffectStatus::read(
			&self
				.caller
				.wait(&reader, "read", &[self.operation.into(), self.source.clone().into()])
				.await?,
		)
	}
	/// Give up the receipt, as `release-effect` answers it.
	pub async fn release(&self, unanswered: &'static str) -> Result<Release, Error> {
		let reply = self
			.caller
			.call(
				self.source,
				"release-effect",
				&[self.operation.into(), self.canonical.into()],
				unanswered,
			)
			.await?;
		super::recovery::read_release(&reply)
	}
	pub async fn result(&self, unanswered: &'static str) -> Result<Argument, Error> {
		self.caller
			.call(
				self.source,
				"effect-result",
				&[self.operation.into(), self.canonical.into()],
				unanswered,
			)
			.await
			.and_then(effect_result)
	}
}

#[cfg(test)]
mod tests {
	use super::local;
	use rooms_application::{
		content::session::local as gestures,
		session::{
			checkpoint::commands::{Command, results},
			command::{Effect, Request, Route},
		},
	};

	/// Every route's wire name, with the route it parses to.
	fn routes() -> impl Iterator<Item = (String, Route)> {
		let name = |value: serde_json::Value| value.as_str().map(str::to_owned).unwrap();
		Command::ALL
			.iter()
			.map(move |&command| (name(serde_json::to_value(command).unwrap()), Route::Checkpoint(command)))
			.chain(
				results::Command::ALL
					.iter()
					.map(move |&command| (name(serde_json::to_value(command).unwrap()), Route::Result(command))),
			)
			.chain(
				Effect::ALL
					.iter()
					.map(move |&effect| (name(serde_json::to_value(effect).unwrap()), Route::Effect(effect))),
			)
	}

	#[test]
	fn a_command_intent_is_local_exactly_when_admission_routes_it_as_a_workspace_gesture() {
		let mut seen = 0;
		for (name, route) in routes() {
			// `linkRoom` parses to no route, because the session exposes
			// `ensureRoomLink` for it.
			if Route::parse(&name) != Some(route) {
				continue;
			}
			let canonical = Request::<String>::from_parts("op", 7, &name, &[])
				.unwrap()
				.canonical()
				.unwrap();
			assert_eq!(local(&canonical), gestures::recognizes(route), "{name}");
			seen += usize::from(gestures::recognizes(route));
		}
		assert!(seen > 0, "some route is a workspace gesture");
	}

	#[test]
	fn an_intent_that_names_no_command_is_not_local() {
		assert!(!local(r#"{"operation":"op","upload":"post","conversation":"room"}"#));
		assert!(!local(r#"["op",7,"noSuchCommand",[]]"#));
		assert!(!local(r#"["op",7,"setDraft"]"#));
		assert!(!local(""));
	}
}
