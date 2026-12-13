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
use std::{fmt, io, sync::Arc, time::Duration};
use tokio::{
	io::AsyncWriteExt,
	process::ChildStdin,
	sync::{
		OwnedSemaphorePermit, Semaphore,
		mpsc::{self, error::TryRecvError},
		watch,
	},
	time::{Instant, timeout_at},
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
	/// the harness's input. Its batch budget also covers writes made in
	/// response to a provider that keeps speaking without reading.
	lines: Writer,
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
		self.lines.write(lines);
	}

	pub(super) fn failures(&self) -> Failures {
		self.lines.failures()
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

/// Bound a local stdin batch from admission. The timer must run independently
/// of stdout publication, which can be waiting on this write's receipt.
pub(super) const WRITE_TIMEOUT: Duration = Duration::from_secs(10);
const WRITE_BYTES: usize = 4 * super::MAX_LINE_BYTES;

#[derive(Clone, Debug)]
pub(super) enum WriteFailure {
	QueueFull,
	TimedOut,
	Io(Arc<io::Error>),
}

impl fmt::Display for WriteFailure {
	fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
		match self {
			Self::QueueFull => f.write_str("the harness input queue reached its limit"),
			Self::TimedOut => f.write_str("the harness did not read its input in time"),
			Self::Io(error) => write!(f, "writing the harness's input failed: {error}"),
		}
	}
}

pub(super) type Failures = watch::Receiver<Option<WriteFailure>>;

async fn failure(failures: &mut Failures) -> WriteFailure {
	match failures
		.wait_for(Option::is_some)
		.await
		.ok()
		.and_then(|failure| failure.as_ref().cloned())
	{
		Some(failure) => failure,
		None => std::future::pending().await,
	}
}

pub(super) async fn failed(failures: Option<&mut Failures>) -> WriteFailure {
	match failures {
		Some(failures) => failure(failures).await,
		None => std::future::pending().await,
	}
}

fn report(failed: &watch::Sender<Option<WriteFailure>>, failure: WriteFailure) {
	failed.send_if_modified(|first| {
		if first.is_some() {
			return false;
		}
		*first = Some(failure);
		true
	});
}

/// Instructions to the single writer follow the order they were queued in.
struct Write {
	lines: Vec<String>,
	deadline: Instant,
	complete: Option<Box<dyn FnOnce(bool) + Send>>,
	_space: OwnedSemaphorePermit,
}

impl Drop for Write {
	fn drop(&mut self) {
		if let Some(complete) = self.complete.take() {
			complete(false);
		}
	}
}

pub(super) struct Writer {
	lines: mpsc::UnboundedSender<Write>,
	space: Arc<Semaphore>,
	failed: watch::Sender<Option<WriteFailure>>,
}

impl Writer {
	pub(super) fn failures(&self) -> Failures {
		self.failed.subscribe()
	}

	pub(super) fn write(&self, lines: Vec<String>) {
		self.queue(lines, None);
	}

	/// Confirm an answer only after its complete payload reached stdin.
	pub(super) fn confirm(&self, lines: Vec<String>, complete: impl FnOnce(bool) + Send + 'static) {
		self.queue(lines, Some(Box::new(complete)));
	}

	fn queue(&self, lines: Vec<String>, complete: Option<Box<dyn FnOnce(bool) + Send>>) {
		let bytes = lines.iter().fold(
			std::mem::size_of::<Write>().saturating_add(lines.capacity().saturating_mul(std::mem::size_of::<String>())),
			|total, line| total.saturating_add(line.capacity()),
		);
		let space = u32::try_from(bytes)
			.ok()
			.filter(|_| !lines.is_empty() && self.failed.borrow().is_none())
			.and_then(|bytes| self.space.clone().try_acquire_many_owned(bytes).ok());
		let Some(space) = space else {
			if !lines.is_empty() {
				report(&self.failed, WriteFailure::QueueFull);
			}
			if let Some(complete) = complete {
				complete(false);
			}
			return;
		};
		let _ = self.lines.send(Write {
			lines,
			deadline: Instant::now() + WRITE_TIMEOUT,
			complete,
			_space: space,
		});
	}
}

/// Write the input in order, then close it when its last writer is dropped.
pub(super) fn writer(mut stdin: ChildStdin) -> Writer {
	let (lines, mut written) = mpsc::unbounded_channel::<Write>();
	let (failed, mut failures) = watch::channel(None);
	let reporting = failed.clone();
	tokio::spawn(async move {
		// Dropping the last writer still drains admitted batches.
		while let Some(mut write) = written.recv().await {
			let completed = if write.deadline <= Instant::now() {
				Err(WriteFailure::TimedOut)
			} else {
				tokio::select! {
					biased;
					failed = failure(&mut failures) => Err(failed),
					result = timeout_at(write.deadline, async {
						for line in &write.lines {
							stdin.write_all(line.as_bytes()).await?;
						}
						Ok::<(), io::Error>(())
					}) => match result {
						Ok(Ok(())) => Ok(()),
						Ok(Err(error)) => Err(WriteFailure::Io(Arc::new(error))),
						Err(_) => Err(WriteFailure::TimedOut),
					},
				}
			};
			if let Some(reported) = write.complete.take() {
				reported(completed.is_ok());
			}
			if let Err(failure) = completed {
				// A partial batch leaves the stream unusable. Close stdin and
				// drop queued callbacks so no answer slot keeps waiting.
				report(&reporting, failure);
				break;
			}
		}
	});
	Writer {
		lines,
		space: Arc::new(Semaphore::new(WRITE_BYTES)),
		failed,
	}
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
	#[tokio::test]
	async fn a_provider_that_stops_reading_cannot_grow_the_input_queue() {
		use std::process::Stdio;
		use tokio::sync::oneshot;

		let mut child = tokio::process::Command::new("sleep")
			.arg("30")
			.stdin(Stdio::piped())
			.kill_on_drop(true)
			.spawn()
			.unwrap();
		let pipe = super::writer(child.stdin.take().unwrap());
		let (settle, admitted) = oneshot::channel();
		pipe.confirm(vec!["x".repeat(WRITE_BYTES / 2)], move |written| {
			settle.send(written).unwrap();
		});
		let (settle, overflow) = oneshot::channel();
		pipe.confirm(vec!["y".repeat(WRITE_BYTES / 2)], move |written| {
			settle.send(written).unwrap();
		});
		assert!(!overflow.await.unwrap());
		assert!(!admitted.await.unwrap());
		assert!(matches!(failure(&mut pipe.failures()).await, WriteFailure::QueueFull));
		child.kill().await.unwrap();
	}

	#[tokio::test]
	async fn a_closed_agent_input_refuses_a_queued_answer() {
		use std::process::Stdio;
		use tokio::io::{AsyncBufReadExt, BufReader};
		use tokio::sync::oneshot;

		let mut child = tokio::process::Command::new("sh")
			.args(["-c", "exec 0<&-; echo ready; exec sleep 30"])
			.stdin(Stdio::piped())
			.stdout(Stdio::piped())
			.kill_on_drop(true)
			.spawn()
			.unwrap();
		let stdout = child.stdout.take().unwrap();
		let mut lines = BufReader::new(stdout).lines();
		assert_eq!(lines.next_line().await.unwrap().as_deref(), Some("ready"));
		let pipe = super::writer(child.stdin.take().unwrap());
		let (settle, result) = oneshot::channel();
		pipe.confirm(vec!["answer\n".to_owned()], move |written| {
			let _ = settle.send(written);
		});
		assert!(!result.await.unwrap());
		assert!(matches!(failure(&mut pipe.failures()).await, WriteFailure::Io(_)));
		child.kill().await.unwrap();
	}

	#[tokio::test]
	async fn ordinary_eof_drains_queued_input_without_reporting_a_failure() {
		use futures_util::FutureExt;
		use std::process::Stdio;
		use tokio::sync::oneshot;

		let mut child = tokio::process::Command::new("cat")
			.stdin(Stdio::piped())
			.stdout(Stdio::null())
			.kill_on_drop(true)
			.spawn()
			.unwrap();
		let pipe = writer(child.stdin.take().unwrap());
		let mut failures = pipe.failures();
		let (settle, reported) = oneshot::channel();
		pipe.confirm(vec!["answer\n".into()], move |written| settle.send(written).unwrap());
		drop(pipe);
		assert!(reported.await.unwrap());
		assert!(child.wait().await.unwrap().success());
		assert!(failure(&mut failures).now_or_never().is_none());
	}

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
