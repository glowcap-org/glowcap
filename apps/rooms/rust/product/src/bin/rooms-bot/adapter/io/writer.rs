//! The harness's input. One thread writes each step's lines to the
//! harness's standard input, whole and in order, while the adapter's loop
//! goes on reading. Each step's lines go on a bounded queue as one batch,
//! so a batch is never split, and a full queue means only that the harness
//! stopped reading for that many steps.
use super::{Input, start_thread};
use crate::bot::{Error, harness::acp::answer_delivery, runner::MAX_LINE_BYTES};
use std::{
	io::{self, Write},
	process::ChildStdin,
	sync::mpsc::{self, SyncSender},
};
use tokio::sync::mpsc as lanes;

#[cfg(test)]
mod tests;
#[cfg(test)]
pub(in crate::bot::adapter) use tests::through_a_late_reader;

/// How many steps' batches wait for a harness that stopped reading. The
/// harness can be writing its own output while its input pipe is full, so
/// the loop keeps draining that output, and client EOF starts the shutdown
/// clock while the writer waits. A step past these fails the run at its
/// owning loop.
const STEPS_QUEUED: usize = 8;

/// One step's lines for the harness.
pub(super) struct Batch {
	lines: Vec<String>,
	/// The answer whose delivery the batch's last line reports.
	answer_receipt: Option<u64>,
}

/// Queue `lines` as one batch for the harness's input, and say whether it
/// was queued. A line over the frame limit refuses the whole batch before
/// any of it is queued. A harness whose input closed takes nothing, and its
/// closed output and exit status carry its reason.
pub(super) fn write_provider(
	input: Option<&SyncSender<Batch>>,
	lines: Vec<String>,
	answer_receipt: Option<u64>,
) -> Result<bool, Error> {
	let Some(input) = input.filter(|_| !lines.is_empty()) else {
		return Ok(false);
	};
	let context = Error::io("writing harness input");
	if lines.iter().any(|line| line.len() > MAX_LINE_BYTES) {
		return Err(context(io::Error::new(
			io::ErrorKind::InvalidData,
			"command exceeds the harness frame limit",
		)));
	}
	match input.try_send(Batch { lines, answer_receipt }) {
		Ok(()) => Ok(true),
		Err(mpsc::TrySendError::Full(_)) => Err(context(io::Error::new(
			io::ErrorKind::WouldBlock,
			"the harness input queue is full",
		))),
		Err(mpsc::TrySendError::Disconnected(_)) => Ok(false),
	}
}

pub(super) trait Pipe: Write + Send + 'static {
	fn finish(self);
}
impl Pipe for ChildStdin {
	fn finish(self) {}
}
impl Pipe for std::os::unix::net::UnixStream {
	fn finish(self) {
		// The reader still holds the other handle. Send EOF after the final batch.
		// best-effort: a disconnected agent has already closed its end.
		let _ = self.shutdown(std::net::Shutdown::Write);
	}
}

/// Start the thread that writes each batch queued for the harness's
/// `input`, and give back the queue's sender. A batch's answer is reported
/// delivered once its last line is written, or not once a write fails.
pub(super) fn writer(input: impl Pipe, events: lanes::Sender<Input>) -> Result<SyncSender<Batch>, Error> {
	writer_with_receipts(input, events, answer_delivery::report)
}

fn writer_with_receipts(
	mut input: impl Pipe,
	events: lanes::Sender<Input>,
	report_receipt: impl Fn(u64, bool) + Send + 'static,
) -> Result<SyncSender<Batch>, Error> {
	let (send, batches) = mpsc::sync_channel::<Batch>(STEPS_QUEUED);
	start_thread("starting the harness stdin writer", move || {
		for Batch { lines, answer_receipt } in batches {
			let written = lines
				.iter()
				.try_for_each(|line| input.write_all(line.as_bytes()))
				.and_then(|()| input.flush());
			if let Some(receipt) = answer_receipt {
				report_receipt(receipt, written.is_ok());
			}
			if let Err(error) = written {
				// The reader reports an input whose other end is gone.
				if !matches!(error.kind(), io::ErrorKind::BrokenPipe | io::ErrorKind::ConnectionReset) {
					// best-effort: an adapter that already exited needs no error.
					let _ = events.blocking_send(Input::Failed(Error::io("writing harness input")(error)));
				}
				return;
			}
		}
		input.finish();
	})?;
	Ok(send)
}
