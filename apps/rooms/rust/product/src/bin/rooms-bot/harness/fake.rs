//! The scripted adapter for process tests. It drives `rooms-bot-fake-harness`,
//! which obeys directives in its prompt. Only a build with the `test-support`
//! feature, or a test build, has it.
use super::{
	Act, ExitRule, FailureKind, Harness, Invocation, Signal, Stdin, Step, Tool, Turn,
	lines::{is_uuid, resumable},
};
use serde_json::Value;

/// The scripted adapter.
pub struct Fake;

/// A session signal for an id the stand-in reported, when it has the expected
/// form. A malformed id is dropped so it can never be stored and resumed.
fn session(id: Option<&str>) -> Option<Signal> {
	id.filter(|id| is_uuid(id)).map(|id| Signal::Session(id.to_owned()))
}

/// The stand-in program `name`, built beside this executable.
pub fn companion(name: &str) -> std::ffi::OsString {
	std::env::current_exe()
		.ok()
		.and_then(|exe| exe.parent().map(|dir| dir.join(name)))
		.map_or_else(|| name.into(), Into::into)
}

impl Harness for Fake {
	/// A check-in runs the stand-in once, fresh, as any turn does.
	fn checks_in(&self) -> bool {
		true
	}
	fn name(&self) -> &'static str {
		"fake"
	}
	fn program(&self) -> std::ffi::OsString {
		companion("rooms-bot-fake-harness")
	}
	fn invocation(&self, turn: &Turn<'_>) -> Invocation {
		let mut args = Vec::new();
		let resume = resumable(turn.session.as_ref().map(|resume| resume.id.as_str()));
		if let Some(session) = &resume {
			args.push("--resume".into());
			args.push(session.into());
		}
		args.push("--system".into());
		args.push(turn.system.into());
		if let Some(model) = turn.model {
			args.push("--model".into());
			args.push(model.into());
		}
		args.push("--permission".into());
		args.push(turn.permission.as_str().into());
		Invocation {
			program: self.program(),
			args,
			env: vec![("GLOWCAP_ROOMS_BOT_WORKDIR".into(), turn.workdir.into())],
			stdin: Stdin::Prompt(turn.prompt.to_owned()),
			prepare: Vec::new(),
			resume,
		}
	}
	fn read(&self, line: &str) -> Vec<Signal> {
		let Ok(Value::Object(fields)) = serde_json::from_str::<Value>(line) else {
			return Vec::new();
		};
		let text = |key: &str| fields.get(key).and_then(Value::as_str).map(str::to_owned);
		let mut signals: Vec<_> = session(text("session").as_deref()).into_iter().collect();
		let within = text("within");
		let mut step = |act| signals.push(Signal::Step(Step::of(act).within(within.as_deref())));
		if let Some(task) = text("handed") {
			step(Act::Begin {
				key: text("key").unwrap_or_default(),
				tool: Tool::Agent {
					name: text("agent"),
					summary: None,
					task,
					steps_named: true,
				},
			});
		}
		if let Some(activity) = text("activity") {
			step(Act::Begin {
				key: activity.clone(),
				tool: Tool::Other {
					name: activity,
					input: String::new(),
				},
			});
		}
		if let Some(key) = text("ended") {
			step(Act::End {
				key,
				failed: false,
				result: text("result").unwrap_or_default(),
				cut: false,
			});
		}
		if let Some(partial) = text("text") {
			step(Act::Prose(partial));
		}
		if let Some(answer) = text("final") {
			signals.push(Signal::Final(answer));
		}
		if let Some(session) = text("missing") {
			signals.push(Signal::ResumeMissing {
				session,
				detail: "the fake session is missing".into(),
			});
		}
		if let Some(kind) = text("failure") {
			let kind = match kind.as_str() {
				"auth" => FailureKind::SignIn,
				"rate" => FailureKind::UsageLimit,
				"refused" => FailureKind::Declined,
				"outage" => FailureKind::Outage,
				_ => FailureKind::Crash,
			};
			signals.push(Signal::Failure(kind, text("message").unwrap_or_default()));
		}
		signals
	}
	fn exit(&self) -> ExitRule {
		|code, stderr_tail| {
			(code != Some(0)).then(|| (FailureKind::Crash, format!("exit {code:?}: {}", stderr_tail.trim())))
		}
	}
}

#[cfg(test)]
mod tests {
	use super::*;

	#[test]
	fn lines_become_signals_and_unknown_lines_nothing() {
		let fake = Fake;
		assert_eq!(
			fake.read(r#"{"session":"fa4e0000-0000-4000-8000-000000000001","final":"hi"}"#),
			vec![
				Signal::Session("fa4e0000-0000-4000-8000-000000000001".into()),
				Signal::Final("hi".into())
			]
		);
		assert_eq!(
			fake.read(r#"{"session":"s1","final":"hi"}"#),
			vec![Signal::Final("hi".into())],
			"a session that is not a UUID is dropped"
		);
		assert_eq!(
			fake.read(r#"{"failure":"auth","message":"no key"}"#),
			vec![Signal::Failure(FailureKind::SignIn, "no key".into())]
		);
		assert!(fake.read("not json").is_empty());
		assert!(fake.read(r#"{"other":1}"#).is_empty());
	}

	#[test]
	fn a_session_that_is_not_a_uuid_never_reaches_the_command_line() {
		let invocation = Fake.invocation(&Turn {
			prompt: "hello",
			system: "brief",
			session: Some(crate::bot::harness::Resume {
				id: "garbage".into(),
				chosen: crate::bot::harness::Chosen::default(),
			}),
			workdir: std::path::Path::new("/w/work"),
			home: std::path::Path::new("/w/bot/home"),
			inbox: None,
			state: std::path::Path::new("/w/bot/harness/fake/c1"),
			model: None,
			permission: super::super::Permission::Full,
			extensions: super::super::Extensions::None,
			check_in: false,
		});
		assert!(!invocation.args.iter().any(|arg| arg == "--resume"));
		assert_eq!(invocation.resume, None);
	}

	#[test]
	fn an_exit_without_an_answer_is_a_crash_unless_it_was_clean() {
		assert_eq!(Fake.exit()(Some(0), ""), None);
		assert_eq!(
			Fake.exit()(Some(3), "boom\n").map(|(kind, _)| kind),
			Some(FailureKind::Crash)
		);
	}
}
