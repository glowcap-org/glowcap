//! Ordered ACP stdout. Backpressure pauses provider updates while the bridge
//! continues admitting client replies and writing them to the provider. A
//! client that stops reading is gone, and what the harness writes after
//! that is dropped.
use crate::bot::{Error, runner::MAX_LINE_BYTES};
use std::{
	io::{self, Write},
	mem,
};
use tokio::sync::{mpsc, oneshot};

const MAX_BATCH_BYTES: usize = 4 * MAX_LINE_BYTES;

#[derive(Default)]
struct Pending {
	lines: Vec<String>,
	bytes: usize,
}

impl Pending {
	fn push(&mut self, mut lines: Vec<String>) -> Result<(), Error> {
		let bytes = lines.iter().fold(self.bytes, |total, line| {
			total
				.saturating_add(mem::size_of::<String>())
				.saturating_add(line.capacity())
		});
		if bytes > MAX_BATCH_BYTES {
			return Err(Error::io("writing adapter output")(io::Error::new(
				io::ErrorKind::WouldBlock,
				"the client's ACP output backlog reached its byte limit",
			)));
		}
		self.bytes = bytes;
		self.lines.append(&mut lines);
		Ok(())
	}

	fn take(&mut self) -> Vec<String> {
		self.bytes = 0;
		mem::take(&mut self.lines)
	}
}

/// The lines owed to the client, and the thread that writes them.
pub(super) struct Output {
	/// The writer's queue, until the client stops reading.
	writes: Option<mpsc::Sender<Vec<String>>>,
	pending: Pending,
	written: oneshot::Receiver<()>,
}

impl Output {
	pub(super) fn start() -> Result<Self, Error> {
		let (writes, mut queued) = mpsc::channel::<Vec<String>>(1);
		let (done, written) = oneshot::channel();
		super::start_thread("starting the ACP client writer", move || {
			let mut stdout = io::stdout().lock();
			while let Some(lines) = queued.blocking_recv() {
				if write_client(&mut stdout, lines).is_err() {
					break;
				}
			}
			let _ = done.send(());
		})?;
		Ok(Self {
			writes: Some(writes),
			pending: Pending::default(),
			written,
		})
	}

	/// Whether lines wait for the writer, which pauses the harness's output.
	pub(super) fn backed_up(&self) -> bool {
		!self.pending.lines.is_empty()
	}

	pub(super) fn push(&mut self, lines: Vec<String>) -> Result<(), Error> {
		match self.writes {
			Some(_) => self.pending.push(lines),
			None => Ok(()),
		}
	}

	/// Hand the writer what is pending once it has room. `false` when it
	/// took a batch, and `true` once the client stopped reading, after
	/// which this never resolves.
	pub(super) async fn client_gone(&mut self) -> bool {
		let Some(writes) = &self.writes else {
			return std::future::pending().await;
		};
		if self.pending.lines.is_empty() {
			writes.closed().await;
		} else if let Ok(permit) = writes.reserve().await {
			permit.send(self.pending.take());
			return false;
		}
		self.writes = None;
		self.pending.take();
		true
	}

	/// Write what is pending and wait for the writer to finish.
	pub(super) async fn flush(mut self) {
		if let Some(writes) = self.writes.take()
			&& self.backed_up()
		{
			// best-effort: a client that left reads nothing more.
			let _ = writes.send(self.pending.take()).await;
		}
		// best-effort: a writer that ended has written all it could.
		let _ = self.written.await;
	}
}

fn write_client(stdout: &mut impl Write, lines: Vec<String>) -> io::Result<()> {
	for line in lines {
		stdout.write_all(line.as_bytes())?;
	}
	stdout.flush()
}
