//! How much of an adapter's output the bot holds where both its client and
//! its own adapter hold the same thing: the lines held back behind an echo
//! no prompt is tied to yet, what a harness reports before its session
//! opens, the subagents a session announced, and the terminals its work
//! holds.

/// The most subagents a session announces that the bot remembers.
pub(crate) const MAX_SUBAGENTS: usize = 256;

/// The most terminals a session's work holds at once: those its tool calls
/// run and those that wrote before any call named them.
pub(crate) const MAX_TERMINALS: usize = 256;

/// Updates after a candidate echo can include the whole answer before the
/// adapter acknowledges insertion, and a resumed session can report its
/// history before it opens. Bound the raw bytes and the line count.
pub(crate) const MAX_HELD_BYTES: usize = 2 * crate::bot::runner::MAX_LINE_BYTES;
pub(crate) const MAX_HELD_LINES: usize = 4096;

/// Why a run fails when the adapter writes past what [`Held`] keeps.
pub(crate) const TOO_MANY_HELD: &str = "too many updates before the adapter confirmed the prompt";

/// The lines an adapter wrote after an echo no prompt is tied to yet, in the
/// order written, until the adapter's answer to a prompt ties it.
#[derive(Default)]
pub(crate) struct Held {
	lines: Vec<String>,
	bytes: usize,
}

impl Held {
	/// Hold `line`, or refuse it with [`TOO_MANY_HELD`] when it would pass the
	/// bound, which leaves what is held as it was.
	pub(crate) fn hold(&mut self, line: &str) -> Result<(), &'static str> {
		let bytes = self.bytes.saturating_add(line.len());
		if bytes > MAX_HELD_BYTES || self.lines.len() >= MAX_HELD_LINES {
			return Err(TOO_MANY_HELD);
		}
		self.bytes = bytes;
		self.lines.push(line.to_owned());
		Ok(())
	}

	pub(crate) fn is_empty(&self) -> bool {
		self.lines.is_empty()
	}

	/// What is held, oldest first, which leaves nothing held.
	pub(crate) fn take(&mut self) -> Vec<String> {
		std::mem::take(self).lines
	}
}
