//! The harness writer against real child processes: what it reports of an
//! answer it could not write, a batch it holds whole for a harness that
//! reads late, and the queue a harness that reads nothing fills.
use super::*;
use std::{
	io::{BufRead, BufReader, Read},
	process::{Command, Stdio},
	time::Duration,
};

#[test]
fn the_provider_writer_reports_a_closed_pipe_for_the_exact_answer() {
	let mut child = Command::new("sh")
		.args(["-c", "exec 0<&-; echo ready; exec sleep 30"])
		.stdin(Stdio::piped())
		.stdout(Stdio::piped())
		.spawn()
		.unwrap();
	let mut stdout = BufReader::new(child.stdout.take().unwrap());
	let mut ready = String::new();
	stdout.read_line(&mut ready).unwrap();
	assert_eq!(ready, "ready\n");
	let (events, _received) = lanes::channel(1);
	let (settle, received) = mpsc::sync_channel(1);
	let input = writer_with_receipts(child.stdin.take().unwrap(), events, move |receipt, written| {
		settle.send((receipt, written)).unwrap();
	})
	.unwrap();
	let queued = write_provider(Some(&input), vec!["response\n".to_owned()], Some(27));
	let written = received.recv_timeout(Duration::from_secs(2));
	child.kill().unwrap();
	child.wait().unwrap();
	assert!(queued.unwrap());
	assert!(matches!(written, Ok((27, false))));
}

/// A harness that reads nothing fills its pipe and then the queue, and the
/// step past them fails with the queue full, which ends the adapter.
#[test]
fn a_harness_that_reads_nothing_fills_the_queue() {
	let mut child = Command::new("sh")
		.args(["-c", "exec sleep 30"])
		.stdin(Stdio::piped())
		.spawn()
		.unwrap();
	let (events, _received) = lanes::channel(1);
	let input = writer_with_receipts(child.stdin.take().unwrap(), events, |_, _| {}).unwrap();
	// Each step outgrows the pipe, so the writer holds the first and the
	// queue holds the steps after it.
	let step = || vec![format!("{}\n", "x".repeat(128 * 1024))];
	let mut queued = 0;
	let failed = loop {
		match write_provider(Some(&input), step(), None) {
			Ok(true) if queued <= STEPS_QUEUED + 1 => queued += 1,
			other => break other,
		}
	};
	child.kill().unwrap();
	child.wait().unwrap();
	assert!(queued >= STEPS_QUEUED, "{queued} steps queued");
	let Err(Error::Io { source, .. }) = &failed else {
		panic!("the queue never filled: {failed:?}");
	};
	assert_eq!(source.kind(), io::ErrorKind::WouldBlock);
	assert_eq!(source.to_string(), "the harness input queue is full");
}

/// Write `lines` as one step's batch through the harness writer to a child
/// that starts reading only after the writer has filled its pipe, and give
/// back whether the batch was queued and what the child read.
pub(in crate::bot::adapter) fn through_a_late_reader(lines: Vec<String>) -> (Result<bool, Error>, String) {
	let mut child = Command::new("sh")
		.args(["-c", "sleep 0.5; exec cat"])
		.stdin(Stdio::piped())
		.stdout(Stdio::piped())
		.spawn()
		.unwrap();
	let (events, _received) = lanes::channel(1);
	let input = writer_with_receipts(child.stdin.take().unwrap(), events, |_, _| {}).unwrap();
	let queued = write_provider(Some(&input), lines, None);
	// The writer closes the child's input once it has written what was
	// queued, so the child reads to its end.
	drop(input);
	let mut read = String::new();
	child.stdout.take().unwrap().read_to_string(&mut read).unwrap();
	child.wait().unwrap();
	(queued, read)
}
