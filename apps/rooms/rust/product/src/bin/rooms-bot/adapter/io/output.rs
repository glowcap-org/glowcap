//! Ordered ACP stdout. Backpressure pauses provider updates while the bridge
//! continues admitting client replies and writing them to the provider. A
//! client that closes its end is gone, which the next write finds, and
//! what the harness writes after that is dropped.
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
	/// The client, until it closes its end.
	client: Option<Client>,
	written: oneshot::Receiver<()>,
}

struct Client {
	/// The writer's queue.
	writes: mpsc::Sender<Vec<String>>,
	pending: Pending,
}

/// What [`Output::advance`] did.
pub(super) enum Progress {
	/// The writer took what was pending.
	Handed,
	/// The client closed its end, and what was pending is dropped.
	ClientGone,
}

impl Output {
	pub(super) fn start() -> Result<Self, Error> {
		let (writes, mut queued) = mpsc::channel::<Vec<String>>(1);
		let (done, written) = oneshot::channel();
		super::start_thread("starting the ACP client writer", move || {
			let mut stdout = io::stdout().lock();
			while let Some(lines) = queued.blocking_recv() {
				// A client that cannot be written to is gone, and dropping
				// the queue tells the loop, which ends the harness.
				if write_client(&mut stdout, lines).is_err() {
					break;
				}
			}
			let _ = done.send(());
		})?;
		let pending = Pending::default();
		Ok(Self {
			client: Some(Client { writes, pending }),
			written,
		})
	}

	/// Whether lines wait for the writer, which pauses the harness's output.
	pub(super) fn backed_up(&self) -> bool {
		self.client
			.as_ref()
			.is_some_and(|client| !client.pending.lines.is_empty())
	}

	pub(super) fn push(&mut self, lines: Vec<String>) -> Result<(), Error> {
		match &mut self.client {
			Some(client) => client.pending.push(lines),
			None => Ok(()),
		}
	}

	/// Hand the writer what is pending once it has room, or learn that the
	/// client closed its end. After that this never resolves.
	pub(super) async fn advance(&mut self) -> Progress {
		let Some(client) = &mut self.client else {
			return std::future::pending().await;
		};
		if client.pending.lines.is_empty() {
			client.writes.closed().await;
		} else if let Ok(permit) = client.writes.reserve().await {
			permit.send(client.pending.take());
			return Progress::Handed;
		}
		self.client = None;
		Progress::ClientGone
	}

	/// Write what is pending and wait for the writer to finish.
	pub(super) async fn flush(self) {
		if let Some(mut client) = self.client
			&& !client.pending.lines.is_empty()
		{
			// best-effort: a client that left reads nothing more.
			let _ = client.writes.send(client.pending.take()).await;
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
