//! What a harness reads on its input. One that reads its prompt alone gets
//! it and then the end of input. For one that holds an exchange, the runner
//! names the prompt and whatever is said while the harness works, writes the
//! lines the exchange returns, and keeps the input open until the exchange
//! is settled and nothing waits to be said. Ending the input is how the
//! runner tells the harness the turn is over.
use crate::bot::{
	error::Error,
	harness::{Exchange, Harness, Signal, Stdin},
};
use tokio::{
	io::AsyncWriteExt,
	process::ChildStdin,
	sync::mpsc::{self, error::TryRecvError},
};

/// Names for the messages of one run: one random base, then a count, so
/// naming a message cannot fail once the harness has started. Each is a UUID,
/// the form every harness takes for a message's name.
pub(super) struct Ids {
	base: u128,
	next: u32,
}

impl Ids {
	pub(super) fn new() -> Result<Self, Error> {
		let mut base = [0; 16];
		rooms_platform::entropy::fill(&mut base).map_err(|error| Error::Entropy(error.to_string()))?;
		Ok(Self {
			base: u128::from_be_bytes(base),
			next: 0,
		})
	}

	pub(super) fn mint(&mut self) -> String {
		let name = self.base.wrapping_add(u128::from(self.next));
		self.next = self.next.wrapping_add(1);
		// The version and variant a random UUID carries.
		let name = (name & !(0xf << 76)) | (0x4 << 76);
		let name = (name & !(0x3 << 62)) | (0x2 << 62);
		format!(
			"{:08x}-{:04x}-{:04x}-{:04x}-{:012x}",
			name >> 96,
			(name >> 80) & 0xffff,
			(name >> 64) & 0xffff,
			(name >> 48) & 0xffff,
			name & 0xffff_ffff_ffff
		)
	}
}

/// A harness's input with everything that can fail done, so that a harness
/// that started is always given its prompt.
pub(super) enum Planned {
	Prompt(String),
	Exchange {
		prompt: String,
		exchange: Box<dyn Exchange>,
		ids: Ids,
	},
}

impl Planned {
	pub(super) fn of(stdin: Stdin) -> Result<Self, Error> {
		Ok(match stdin {
			Stdin::Prompt(prompt) => Self::Prompt(prompt),
			Stdin::Exchange { prompt, exchange } => Self::Exchange {
				prompt,
				exchange,
				ids: Ids::new()?,
			},
			Stdin::Thread { .. } => {
				return Err(Error::Usage(
					"a harness that holds a thread runs through its thread".into(),
				));
			}
		})
	}

	/// Give the harness its prompt on `stdin`. An input that stays open is
	/// returned and takes what `said` yields. Otherwise `said` closes here.
	pub(super) fn start(self, mut stdin: ChildStdin, said: mpsc::Receiver<String>) -> Option<Input> {
		match self {
			Self::Exchange {
				prompt,
				exchange,
				mut ids,
			} => {
				let id = ids.mint();
				let mut input = Input::open(stdin, exchange, ids, said);
				let lines = input.exchange.open(&id, &prompt);
				input.write(lines);
				Some(input)
			}
			Self::Prompt(prompt) => {
				tokio::spawn(async move {
					// best-effort: a harness that exits before reading its prompt reports
					// that through its exit status, which the turn already classifies.
					let _ = stdin.write_all(prompt.as_bytes()).await;
				});
				None
			}
		}
	}
}

/// An input that stays open while its harness works.
pub(super) struct Input {
	exchange: Box<dyn Exchange>,
	ids: Ids,
	/// The lines a task writes to the harness, in order. Dropping this ends
	/// the harness's input. It has no bound of its own, because what feeds it
	/// has one: the exchange answers what it reads, and `said` holds the rest.
	lines: mpsc::UnboundedSender<String>,
	said: mpsc::Receiver<String>,
}

impl Input {
	fn open(stdin: ChildStdin, exchange: Box<dyn Exchange>, ids: Ids, said: mpsc::Receiver<String>) -> Self {
		Self {
			exchange,
			ids,
			lines: writer(stdin),
			said,
		}
	}

	fn write(&mut self, lines: Vec<String>) {
		for line in lines {
			// best-effort: the writer ended because the harness stopped reading,
			// and what was said then stays unanswered until the harness's exit
			// ends the run.
			let _ = self.lines.send(line);
		}
	}

	pub(super) fn say(&mut self, text: &str) {
		let id = self.ids.mint();
		let lines = self.exchange.say(&id, text);
		self.write(lines);
	}

	/// Read one line of the harness's output through the exchange.
	pub(super) fn read(&mut self, harness: &dyn Harness, line: &str) -> Vec<Signal> {
		self.exchange.read(harness, line)
	}

	/// Whether the harness was told, or was about to be told, something it
	/// has not answered.
	pub(super) fn owes(&self) -> bool {
		!self.exchange.settled() || !self.said.is_empty()
	}

	/// Whether everything said is answered and nothing waits to be said.
	/// Something that waits is said now, and the exchange decides whether
	/// that leaves it owing an answer. Once this is true the caller drops the
	/// input, which also refuses anything more from whoever holds the other
	/// end of `said`.
	pub(super) fn settled(&mut self) -> bool {
		while self.exchange.settled() {
			match self.said.try_recv() {
				Ok(text) => self.say(&text),
				Err(TryRecvError::Empty | TryRecvError::Disconnected) => return true,
			}
		}
		false
	}
}

/// A task that writes the lines it is sent to `stdin`, in order, and closes
/// the input once every sender is dropped and the lines are written.
pub(super) fn writer(mut stdin: ChildStdin) -> mpsc::UnboundedSender<String> {
	let (lines, mut written) = mpsc::unbounded_channel::<String>();
	tokio::spawn(async move {
		while let Some(line) = written.recv().await {
			// best-effort: a harness that stopped reading reports that through
			// its exit status, which the turn already classifies.
			if stdin.write_all(line.as_bytes()).await.is_err() {
				break;
			}
		}
	});
	lines
}

/// The next thing said to a harness whose input is open. It waits forever
/// when the input is closed or nothing more can be said.
pub(super) async fn next_said(input: &mut Option<Input>) -> String {
	match input {
		Some(input) => match input.said.recv().await {
			Some(text) => text,
			None => std::future::pending().await,
		},
		None => std::future::pending().await,
	}
}

#[cfg(test)]
mod tests {
	use super::*;

	#[test]
	fn each_message_of_a_run_has_its_own_name_in_the_form_of_a_uuid() {
		let mut ids = Ids::new().unwrap();
		let names: Vec<String> = (0..3).map(|_| ids.mint()).collect();
		for name in &names {
			let parts: Vec<&str> = name.split('-').collect();
			assert_eq!(
				parts.iter().map(|part| part.len()).collect::<Vec<_>>(),
				[8, 4, 4, 4, 12]
			);
			assert!(name.bytes().all(|byte| byte == b'-' || byte.is_ascii_hexdigit()));
			assert!(parts[2].starts_with('4'), "{name}");
			assert!(matches!(parts[3].as_bytes()[0], b'8' | b'9' | b'a' | b'b'), "{name}");
		}
		assert!(names[0] != names[1] && names[1] != names[2] && names[0] != names[2]);
	}
}
