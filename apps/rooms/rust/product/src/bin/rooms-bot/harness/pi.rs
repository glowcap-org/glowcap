//! Pi. A turn runs through the bot's own adapter with its Pi plug, which
//! runs `pi --mode rpc` and speaks the bot's ACP profile, so a turn's thread
//! is read as any adapter's is. A scheduled check-in runs `pi --mode json -p`
//! with no tools, extensions, or session, and this reads its stream. Pi has
//! no sandbox, so a safe run is refused.
use super::{
	Act, Extensions, FailureKind, Harness, Invocation, Permission, Signal, Stdin, Step, Turn, acp,
	lines::{self, str_at},
};
use crate::bot::adapter::pi::{self as plug, ended, exit_refusal, failure};
use serde_json::Value;
use std::ffi::OsString;

/// The Pi harness.
pub struct Pi {
	pub(super) rooms: Option<super::mcp::Server>,
}

/// A failure Pi reported, as the run's failure.
fn failed(refusal: &acp::rpc::Refusal) -> Signal {
	Signal::Failure(acp::refusal_kind(refusal), refusal.message.clone())
}

/// The text blocks of one assistant message, joined.
fn answer(message: &Value) -> String {
	let blocks = message.get("content").and_then(Value::as_array);
	let texts = blocks
		.into_iter()
		.flatten()
		.filter(|block| str_at(block, "/type") == Some("text"))
		.filter_map(|block| str_at(block, "/text"));
	texts.collect::<String>().trim().to_owned()
}

impl super::ScheduledHarness for Pi {
	fn scheduled_invocation(&self, turn: &Turn<'_>) -> Invocation {
		let mut args: Vec<OsString> = [
			"--mode",
			"json",
			"-p",
			"--no-session",
			"--no-tools",
			"--exclude-tools",
			"*",
			"--no-themes",
			"--no-context-files",
			"--system-prompt",
			turn.system,
		]
		.map(OsString::from)
		.into();
		args.extend(plug::NOTHING_INSTALLED.map(OsString::from));
		if let Some(model) = turn.model {
			args.extend(["--model".into(), model.into()]);
		}
		Invocation {
			program: "pi".into(),
			args,
			env: vec![],
			stdin: Stdin::Prompt(turn.prompt.into()),
			prepare: vec![],
			resume: None,
		}
	}
}

impl Harness for Pi {
	fn scheduled(&self) -> Option<&dyn super::ScheduledHarness> {
		Some(self)
	}
	fn name(&self) -> &'static str {
		"pi"
	}

	/// What a check-in runs, and what a turn's adapter runs.
	fn program(&self) -> OsString {
		"pi".into()
	}

	fn supports(&self, permission: Permission, home: &std::path::Path) -> Result<(), String> {
		acp::text_home(home)?;
		plug::Pi::supports(permission).map_err(str::to_owned)
	}

	/// The plug turns off what its operator installed when the run loads
	/// nothing.
	fn loads(&self, _extensions: Extensions) -> Result<(), String> {
		Ok(())
	}

	fn invocation(&self, turn: &Turn<'_>) -> Invocation {
		let mut invocation = acp::own("pi", turn, None);
		if turn.permission == Permission::Full
			&& let Some(rooms) = &self.rooms
		{
			let (contents, registration) = rooms.pi(turn.extensions);
			invocation.args.push("--rooms-mcp".into());
			invocation.env.push(registration);
			invocation.prepare.push(super::Prepare::File {
				at: turn.state.join(plug::ROOMS_EXTENSION),
				contents: contents.into(),
			});
		}
		invocation
	}

	fn text_is_delta(&self) -> bool {
		true
	}

	/// A check-in's stream: prose and reasoning as deltas, and an answer as
	/// the text of an assistant message that stopped normally. The exit status
	/// is 0 even when the model call failed, so failures come from the stream:
	/// the last `agent_end`, or a retry that gave up. At `agent_settled` Pi
	/// has finished. A turn's lines are read by its thread, and every other
	/// line carries nothing a check-in needs.
	fn read(&self, text: &str) -> Vec<Signal> {
		let Some(line) = lines::parse(text) else {
			return Vec::new();
		};
		match str_at(&line, "/type") {
			Some("message_update") => {
				let delta = str_at(&line, "/assistantMessageEvent/delta").map(str::to_owned);
				let act = match str_at(&line, "/assistantMessageEvent/type") {
					Some("text_delta") => delta.map(Act::Prose),
					Some("thinking_delta") => delta.map(Act::Reasoning),
					_ => None,
				};
				act.map(|act| Signal::Step(Step::of(act))).into_iter().collect()
			}
			Some("message_end")
				if str_at(&line, "/message/role") == Some("assistant")
					&& str_at(&line, "/message/stopReason") == Some("stop") =>
			{
				line.get("message")
					.map(|message| Signal::Final(answer(message)))
					.into_iter()
					.collect()
			}
			Some("agent_end") => ended(&line).map(|refusal| failed(&refusal)).into_iter().collect(),
			Some("auto_retry_end") if line.get("success").and_then(Value::as_bool) == Some(false) => {
				vec![failed(&failure(
					str_at(&line, "/finalError").unwrap_or("the model call failed"),
				))]
			}
			Some("agent_settled") => {
				let aborted = line.get("aborted").and_then(Value::as_bool) == Some(true);
				let failure = aborted.then(|| Signal::Failure(FailureKind::Crash, "the run was aborted".into()));
				failure.into_iter().chain([Signal::Answered(None)]).collect()
			}
			_ => Vec::new(),
		}
	}

	/// Why a check-in's Pi, or a turn's adapter, exited. The adapter passes
	/// Pi's standard error through, so both read Pi's reasons.
	fn exit(&self, code: Option<i32>, stderr_tail: &str) -> Option<(FailureKind, String)> {
		if code == Some(0) {
			return None;
		}
		let refusal = exit_refusal(code, stderr_tail);
		Some((acp::refusal_kind(&refusal), refusal.message))
	}
}

#[cfg(test)]
mod tests;
