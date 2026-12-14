//! The adapter's loop: it reads the client's lines and the harness's, hands
//! each to the agent, and writes what the agent answers. One thread reads
//! each stream, and the loop owns the harness's process. The harness's
//! standard error passes through to the adapter's, and its end tells the
//! plug why the harness exited. The adapter can receive client input and
//! send it to the harness while its standard output is backpressured.
//!
//! The adapter serves one session over one harness. Once the agent says the
//! session is over and no harness runs, the loop ends and the adapter writes
//! what is pending before its process exits.
use super::{
	agent::{Agent, Turned},
	plug::{Plug, Start},
};
use crate::bot::{
	Error,
	harness::{
		Prepare, Scanner, Skipped,
		acp::{
			answer_delivery,
			rpc::{self, Refusal},
		},
	},
	runner::MAX_LINE_BYTES,
};
use std::{
	io::{self, BufRead, BufReader, Read, Write},
	process::{Child, ChildStdin, Command, Stdio},
	sync::mpsc::{self, SyncSender},
	time::{Duration, Instant},
};
use tokio::sync::mpsc as lanes;

mod output;

/// How long the harness has to exit once the client closes its input,
/// before it is killed.
const SHUTDOWN: Duration = Duration::from_secs(5);

/// How much of the end of the harness's standard error the plug reads.
const TAIL_BYTES: usize = 4096;

enum Input {
	Client(String),
	ClientClosed,
	Out(String),
	Err(String),
	OutClosed,
	ErrClosed,
	/// The harness wrote a line to its standard output over the frame limit,
	/// with what its top level held.
	OutSkipped(Skipped),
	Failed(Error),
}

struct WriteLine {
	line: String,
	/// Only the last frame of a response batch owns its receipt.
	answer_receipt: Option<u64>,
}

/// The harness's process while it runs.
struct Harness {
	child: Child,
	/// Its input, until the session closes it.
	input: Option<SyncSender<WriteLine>>,
	/// Which of its two output streams are still open.
	open: u8,
	/// The end of what it wrote to standard error.
	tail: String,
}

fn start_thread(context: &'static str, run: impl FnOnce() + Send + 'static) -> Result<(), Error> {
	std::thread::Builder::new().spawn(run).map_err(Error::io(context))?;
	Ok(())
}

pub async fn serve<P: Plug>(mut agent: Agent<P>) -> Result<(), Error> {
	// Backpressure provider output independently of client input, including
	// answers the client must send before it can read more of that output.
	let (send, mut provider) = lanes::channel(1);
	let (client, mut requests) = lanes::channel(1);
	start_thread("starting the ACP client reader", move || {
		forward(
			std::io::stdin().lock(),
			&client,
			Input::Client,
			Input::ClientClosed,
			"reading the ACP client",
			Overlong::EndsAdapter,
		)
	})?;
	let mut harness: Option<Harness> = None;
	let (writes, written) = output::writer()?;
	let mut pending = output::Pending::default();
	let mut client_open = true;
	// Once the client closes its input, the harness has until this deadline
	// to finish what it writes and exit.
	let mut ending: Option<Instant> = None;
	let result = loop {
		if ending.is_some_and(|deadline| Instant::now() >= deadline) {
			break Ok(());
		}
		let input = tokio::select! {
			() = shutdown_at(ending) => None,
			() = writes.closed() => None,
			request = requests.recv(), if client_open => Some(request.unwrap_or(Input::ClientClosed)),
			event = provider.recv(), if pending.is_empty() => event,
			permit = writes.reserve(), if !pending.is_empty() => {
				match permit {
					Ok(permit) => permit.send(pending.take()),
					Err(_) => break Ok(()),
				}
				continue;
			}
		};
		let Some(input) = input else {
			break Ok(());
		};
		let turned = match input {
			Input::Failed(error) => break Err(error),
			Input::Client(line) => agent.client(&line),
			Input::ClientClosed => {
				client_open = false;
				let Some(running) = &mut harness else {
					break Ok(());
				};
				drop(running.input.take());
				ending = Some(Instant::now() + SHUTDOWN);
				continue;
			}
			Input::Out(line) => agent.harness(&line),
			Input::OutSkipped(skipped) => match agent.skipped(&skipped) {
				Some(turned) => turned,
				None => {
					let Some(ended) = harness.take() else {
						continue;
					};
					kill(ended);
					let record = skipped.text("type").map(|kind| format!("{kind:?} "));
					let record = record.unwrap_or_default();
					let detail = format!(
						"the harness wrote a {record}line longer than the {MAX_LINE_BYTES} bytes the adapter reads"
					);
					agent.failed(Refusal::new(rpc::INTERNAL_ERROR, detail))
				}
			},
			Input::Err(line) => {
				let mut stderr = io::stderr().lock();
				let escape = if agent.answer_receipts() && line.as_bytes().first() == Some(&answer_delivery::START) {
					"\x1e"
				} else {
					""
				};
				// best-effort: a client that closed diagnostics still receives ACP output.
				let _ = writeln!(stderr, "{escape}{line}");
				if let Some(harness) = &mut harness {
					harness.tail.push_str(&line);
					harness.tail.push('\n');
					let cut = harness.tail.len().saturating_sub(TAIL_BYTES);
					let cut = (cut..harness.tail.len())
						.find(|at| harness.tail.is_char_boundary(*at))
						.unwrap_or(cut);
					harness.tail.drain(..cut);
				}
				continue;
			}
			Input::OutClosed | Input::ErrClosed => {
				let Some(running) = &mut harness else {
					continue;
				};
				running.open -= 1;
				if running.open > 0 {
					continue;
				}
				let Some(mut ended) = harness.take() else {
					continue;
				};
				drop(ended.input.take());
				let deadline = ending.unwrap_or_else(|| Instant::now() + SHUTDOWN);
				match wait_for_exit(&mut ended.child, deadline) {
					Ok(status) => agent.exited(status.code(), &ended.tail),
					Err(error) => {
						kill(ended);
						agent.failed(Refusal::new(rpc::INTERNAL_ERROR, error.to_string()))
					}
				}
			}
		};
		if let Err(error) = apply(turned, &mut agent, &mut harness, &send, &mut pending) {
			break Err(error);
		}
		if harness.is_none() && (ending.is_some() || agent.over()) {
			break Ok(());
		}
	};
	if let Some(harness) = harness {
		kill(harness);
	}
	if result.is_ok() {
		let deadline = ending.unwrap_or_else(|| Instant::now() + SHUTDOWN);
		tokio::select! {
			() = shutdown_at(Some(deadline)) => {}
			() = output::flush(writes, pending, written) => {}
		}
	}
	result
}

async fn shutdown_at(ending: Option<Instant>) {
	match ending {
		Some(deadline) => tokio::time::sleep_until(deadline.into()).await,
		None => std::future::pending().await,
	}
}

/// Do what the agent answered: start the harness, order its output, write
/// its input, and close its input when the session closes.
fn apply<P: Plug>(
	turned: Turned,
	agent: &mut Agent<P>,
	harness: &mut Option<Harness>,
	send: &lanes::Sender<Input>,
	pending: &mut output::Pending,
) -> Result<(), Error> {
	let Turned {
		mut client,
		harness: mut lines,
		answer_receipt,
		start,
		closed,
	} = turned;
	if let Some(start) = start {
		let spawned = Prepare::all(&start.prepare)
			.map_err(|reason| format!("could not be prepared: {reason}"))
			.and_then(|()| spawn(&start).map_err(|error| format!("did not start: {error}")));
		match spawned {
			Ok(child) => {
				// Give the loop ownership before starting any worker so a
				// partial startup failure also kills and reaps the child.
				let running = harness.insert(Harness {
					child,
					input: None,
					open: 2,
					tail: String::new(),
				});
				let child = &mut running.child;
				if let (Some(out), Some(err)) = (child.stdout.take(), child.stderr.take()) {
					let (outs, errs) = (send.clone(), send.clone());
					start_thread("starting the harness stdout reader", move || {
						forward(
							BufReader::new(out),
							&outs,
							Input::Out,
							Input::OutClosed,
							"reading harness stdout",
							Overlong::Scanned,
						)
					})?;
					start_thread("starting the harness stderr reader", move || {
						forward(
							BufReader::new(err),
							&errs,
							Input::Err,
							Input::ErrClosed,
							"reading harness stderr",
							Overlong::Skipped,
						)
					})?;
				}
				lines.splice(0..0, start.lines);
				running.input = child
					.stdin
					.take()
					.map(|input| writer(input, send.clone()))
					.transpose()?;
			}
			Err(reason) => {
				let program = start.program.to_string_lossy();
				let detail = format!("{program} {reason}");
				client.extend(agent.failed(Refusal::new(rpc::INTERNAL_ERROR, detail)).client);
			}
		}
	}
	pending.push(client)?;
	let provider = harness.as_ref().and_then(|harness| harness.input.as_ref());
	let queued = write_provider(provider, lines, answer_receipt)?;
	if !queued && let Some(receipt) = answer_receipt {
		answer_delivery::report(receipt, false);
	}
	if closed && let Some(harness) = harness {
		drop(harness.input.take());
	}
	Ok(())
}

/// Start the harness `start` names, with its input, output, and error
/// piped to the adapter.
fn spawn(start: &Start) -> io::Result<Child> {
	Command::new(&start.program)
		.args(&start.args)
		.current_dir(&start.cwd)
		.envs(start.env.iter().map(|(name, value)| (name, value)))
		.stdin(Stdio::piped())
		.stdout(Stdio::piped())
		.stderr(Stdio::piped())
		.spawn()
}

fn write_provider(
	input: Option<&SyncSender<WriteLine>>,
	lines: Vec<String>,
	answer_receipt: Option<u64>,
) -> Result<bool, Error> {
	let Some(input) = input.filter(|_| !lines.is_empty()) else {
		return Ok(false);
	};
	let mut lines = lines.into_iter().peekable();
	while let Some(line) = lines.next() {
		let context = Error::io("writing harness input");
		if line.len() > MAX_LINE_BYTES {
			return Err(context(io::Error::new(
				io::ErrorKind::InvalidData,
				"command exceeds the harness frame limit",
			)));
		}
		let receipt = if lines.peek().is_none() { answer_receipt } else { None };
		match input.try_send(WriteLine {
			line,
			answer_receipt: receipt,
		}) {
			Ok(()) => {}
			Err(mpsc::TrySendError::Full(_)) => {
				return Err(context(io::Error::new(
					io::ErrorKind::WouldBlock,
					"the harness input queue is full",
				)));
			}
			// Its closed output and exit status carry the provider's reason.
			Err(mpsc::TrySendError::Disconnected(_)) => return Ok(false),
		}
	}
	Ok(true)
}

/// Read the rest of a line through `scanner` without holding it, to its
/// newline or the end of the stream.
fn scan_rest(from: &mut impl BufRead, scanner: &mut Scanner) -> io::Result<()> {
	loop {
		let available = match from.fill_buf() {
			Ok(available) => available,
			Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
			Err(error) => return Err(error),
		};
		if available.is_empty() {
			return Ok(());
		}
		let end = available.iter().position(|byte| *byte == b'\n');
		let count = end.map_or(available.len(), |at| at + 1);
		scanner.feed(&available[..count - usize::from(end.is_some())]);
		from.consume(count);
		if end.is_some() {
			return Ok(());
		}
	}
}

/// The harness can be writing its own output while its input pipe is full.
/// Keep draining the output, and allow client EOF to start the shutdown clock
/// while this writer waits. Eight bounded frames hold the startup commands
/// and a second exchange. A full queue fails the run at its owning loop.
fn writer(input: ChildStdin, events: lanes::Sender<Input>) -> Result<SyncSender<WriteLine>, Error> {
	writer_with_receipts(input, events, answer_delivery::report)
}

fn writer_with_receipts(
	mut input: ChildStdin,
	events: lanes::Sender<Input>,
	report_receipt: impl Fn(u64, bool) + Send + 'static,
) -> Result<SyncSender<WriteLine>, Error> {
	let (send, lines) = mpsc::sync_channel::<WriteLine>(8);
	start_thread("starting the harness stdin writer", move || {
		for WriteLine { line, answer_receipt } in lines {
			let written = input.write_all(line.as_bytes()).and_then(|()| input.flush());
			if let Some(receipt) = answer_receipt {
				report_receipt(receipt, written.is_ok());
			}
			if let Err(error) = written {
				if error.kind() != io::ErrorKind::BrokenPipe {
					// best-effort: an adapter that already exited needs no error.
					let _ = events.blocking_send(Input::Failed(Error::io("writing harness input")(error)));
				}
				return;
			}
		}
	})?;
	Ok(send)
}

#[cfg(test)]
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

/// End a harness that outlived its deadline, or whose client stopped
/// reading.
fn kill(mut harness: Harness) {
	// best-effort: the harness may have exited since its last line.
	let _ = harness.child.kill();
	// best-effort: reaping a killed child only keeps the process table tidy.
	let _ = harness.child.wait();
}

/// Both pipes can close while the child is still alive. Give it the rest of
/// its shutdown interval to exit before the owner kills and reaps it.
fn wait_for_exit(child: &mut Child, deadline: Instant) -> io::Result<std::process::ExitStatus> {
	loop {
		if let Some(status) = child.try_wait()? {
			return Ok(status);
		}
		let left = deadline.saturating_duration_since(Instant::now());
		if left.is_zero() {
			return Err(io::Error::new(
				io::ErrorKind::TimedOut,
				"the harness closed its output but did not exit before the shutdown deadline",
			));
		}
		std::thread::sleep(left.min(Duration::from_millis(10)));
	}
}

/// What `forward` does with a line over the frame limit.
#[derive(Clone, Copy)]
enum Overlong {
	/// Fail the read, which ends the adapter.
	EndsAdapter,
	/// Skip the line without holding it, and pass on what its top level
	/// held.
	Scanned,
	/// Skip the line without holding it, and pass a note of its length on
	/// as a line of the stream.
	Skipped,
}

/// Forward bounded frames. A client line over the frame limit ends the
/// adapter, so no client request goes unanswered. That failure comes even when
/// the sender never finishes the line. A harness standard output line over it
/// is skipped with the scalar members of its top level, and the plug says
/// whether the harness goes on without it, because standard output carries
/// the protocol's state and the lost line may be the one a prompt, a setting
/// change, or an open waits on. A harness standard error line over it is
/// skipped with a note, because standard error carries only diagnostics.
fn forward(
	mut from: impl BufRead,
	to: &lanes::Sender<Input>,
	line: fn(String) -> Input,
	closed: Input,
	context: &'static str,
	overlong: Overlong,
) {
	loop {
		let mut bytes = Vec::new();
		let read = (&mut from)
			.take(MAX_LINE_BYTES as u64 + 1)
			.read_until(b'\n', &mut bytes);
		let input = match read {
			Ok(0) => closed,
			Ok(n) if n > MAX_LINE_BYTES && matches!(overlong, Overlong::Scanned) => {
				let mut scanner = Scanner::default();
				let ended = bytes.last() == Some(&b'\n');
				scanner.feed(&bytes[..bytes.len() - usize::from(ended)]);
				let rest = if ended {
					Ok(())
				} else {
					scan_rest(&mut from, &mut scanner)
				};
				match rest {
					Ok(()) => {
						if to.blocking_send(Input::OutSkipped(scanner.finish())).is_err() {
							return;
						}
						continue;
					}
					Err(error) => Input::Failed(Error::io(context)(error)),
				}
			}
			Ok(n) if n > MAX_LINE_BYTES && matches!(overlong, Overlong::Skipped) => {
				// The rest of the line is read and dropped without holding it.
				let rest = if bytes.last() == Some(&b'\n') {
					Ok(0)
				} else {
					from.skip_until(b'\n')
				};
				match rest {
					Ok(rest) => {
						let note = format!(
							"(a line of {} bytes, longer than the adapter reads, was skipped)",
							n + rest
						);
						if to.blocking_send(line(note)).is_err() {
							return;
						}
						continue;
					}
					Err(error) => Input::Failed(Error::io(context)(error)),
				}
			}
			Ok(n) if n > MAX_LINE_BYTES => Input::Failed(Error::io(context)(io::Error::new(
				io::ErrorKind::InvalidData,
				format!("line exceeds the {MAX_LINE_BYTES}-byte frame limit"),
			))),
			Ok(_) => {
				if bytes.last() == Some(&b'\n') {
					bytes.pop();
				}
				if bytes.last() == Some(&b'\r') {
					bytes.pop();
				}
				if to
					.blocking_send(line(String::from_utf8_lossy(&bytes).into_owned()))
					.is_err()
				{
					return;
				}
				continue;
			}
			Err(error) => Input::Failed(Error::io(context)(error)),
		};
		// best-effort: a loop that stopped listening needs no further input.
		let _ = to.blocking_send(input);
		return;
	}
}
