//! The log of calls the stand-in answers, in `calls.jsonl`, and of the
//! activity reads in `echoes.jsonl`.
use super::{Base, ConversationId, Files, GO_WAIT, Outgoing, POLL, RoomsError, append, unreachable};
use serde::Serialize;
use tokio::time::{Instant, sleep};

#[derive(Serialize)]
struct Call<'a> {
	call: &'a str,
	operation: &'a str,
	conversation: &'a str,
	text: &'a str,
	base: u64,
}

impl Files {
	/// Write `asked`, then answer once `go` exists, or fail after [`GO_WAIT`].
	pub(super) async fn wait_for(&self, asked: &str, go: &str) -> Result<(), RoomsError> {
		std::fs::write(self.directory.join(asked), "").map_err(unreachable)?;
		let ends = Instant::now() + GO_WAIT;
		while !self.directory.join(go).exists() {
			if Instant::now() >= ends {
				return Err(unreachable(format!("{go} never appeared")));
			}
			sleep(POLL).await;
		}
		Ok(())
	}

	/// Log a look at an open, which names its peer and has no text.
	pub(super) fn log_open(
		&self,
		verb: &str,
		operation: &str,
		base: Base,
		introduction: &rooms_services::session::attached::Introduction,
	) -> Result<(), RoomsError> {
		let conversation = ConversationId::new(introduction.peer.as_str());
		let look = Outgoing::say(&conversation, operation, "");
		self.log(verb, &look, base)
	}

	/// Log a call about the agent's action under `operation`, which names no
	/// conversation or base.
	pub(super) fn log_action(&self, verb: &str, operation: &str) -> Result<(), RoomsError> {
		let nowhere = ConversationId::new("");
		let look = Outgoing::say(&nowhere, operation, "");
		self.log(verb, &look, Base(0))
	}

	pub(super) fn log(&self, call: &str, line: &Outgoing<'_>, base: Base) -> Result<(), RoomsError> {
		append(
			&self.directory.join("calls.jsonl"),
			&Call {
				call,
				operation: line.operation,
				conversation: line.conversation.as_str(),
				text: line.text,
				base: base.0,
			},
		)
	}

	/// Log a read of activity's echo of `line`, apart from `calls.jsonl` so a
	/// call log lists only what reaches the session as a command.
	pub(super) fn log_echo(&self, line: &Outgoing<'_>) -> Result<(), RoomsError> {
		append(
			&self.directory.join("echoes.jsonl"),
			&serde_json::json!({"operation": line.operation, "conversation": line.conversation.as_str()}),
		)
	}

	/// The operations whose echo the bot read, in order.
	#[cfg(test)]
	pub fn echo_reads(&self) -> Result<Vec<String>, RoomsError> {
		Ok(super::rows::<serde_json::Value>(&self.directory.join("echoes.jsonl"))?
			.iter()
			.filter_map(|row| row["operation"].as_str().map(str::to_owned))
			.collect())
	}
}
