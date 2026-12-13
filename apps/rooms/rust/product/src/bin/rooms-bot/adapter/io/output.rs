//! Ordered ACP stdout. Backpressure pauses provider updates while the bridge
//! continues admitting client replies and writing them to the provider.
use crate::bot::{Error, runner::MAX_LINE_BYTES};
use std::{
	io::{self, Write},
	mem,
};
use tokio::sync::{mpsc, oneshot};

const MAX_BATCH_BYTES: usize = 4 * MAX_LINE_BYTES;

#[derive(Default)]
pub(super) struct Pending {
	lines: Vec<String>,
	bytes: usize,
}

impl Pending {
	pub(super) fn is_empty(&self) -> bool {
		self.lines.is_empty()
	}

	pub(super) fn push(&mut self, mut lines: Vec<String>) -> Result<(), Error> {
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

	pub(super) fn take(&mut self) -> Vec<String> {
		self.bytes = 0;
		mem::take(&mut self.lines)
	}
}

type Writer = (mpsc::Sender<Vec<String>>, oneshot::Receiver<()>);

pub(super) fn writer() -> Result<Writer, Error> {
	let (send, mut writes) = mpsc::channel::<Vec<String>>(1);
	let (done, written) = oneshot::channel();
	super::start_thread("starting the ACP client writer", move || {
		let mut stdout = io::stdout().lock();
		while let Some(lines) = writes.blocking_recv() {
			if write_client(&mut stdout, lines).is_err() {
				break;
			}
		}
		let _ = done.send(());
	})?;
	Ok((send, written))
}

fn write_client(stdout: &mut impl Write, lines: Vec<String>) -> io::Result<()> {
	for line in lines {
		stdout.write_all(line.as_bytes())?;
	}
	stdout.flush()
}

pub(super) async fn flush(writes: mpsc::Sender<Vec<String>>, mut pending: Pending, written: oneshot::Receiver<()>) {
	if !pending.is_empty() {
		let _ = writes.send(pending.take()).await;
	}
	drop(writes);
	let _ = written.await;
}
