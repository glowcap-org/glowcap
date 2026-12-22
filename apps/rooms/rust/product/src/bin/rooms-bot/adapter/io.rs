//! The adapter's loop: it reads the client's lines and the harness's, hands
//! each to the agent, and writes what the agent answers. One thread reads
//! each stream, and the loop owns the harness's process. The harness's
//! standard error passes through to the adapter's, and its end tells the
//! plug why the harness exited. The adapter can receive client input and
//! send it to the harness while its standard output is backpressured.
//!
//! The adapter serves one session over one harness. Once the agent says the
//! session is over and no harness runs, the loop ends and the adapter writes
//! what is pending before its process exits. A harness that ended while the
//! client still held the session open fails the adapter's process with the
//! reason the plug gives, so the bot reads that reason as the adapter's exit.
use super::{
	agent::{Agent, Turned},
	plug::{Endpoint, Plug, Start},
};
use crate::bot::{
	Error,
	harness::{
		Prepare, Scanner, Skipped,
		acp::{
			answer_delivery,
			rpc::{self, Refusal},
		},
		lines,
	},
	runner::MAX_LINE_BYTES,
};
use std::{
	io::{self, BufRead, BufReader, Read, Write},
	process::{Child, Command, Stdio},
	sync::mpsc::SyncSender,
	time::{Duration, Instant},
};
use tokio::sync::mpsc as lanes;
#[cfg(test)]
pub(super) use writer::through_a_late_reader;
use writer::{Batch, write_provider, writer};

mod output;
mod writer;

/// How long the harness has to exit once the client closes its input or
/// stops reading, before it is killed.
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

/// A socket has one output stream and no child to reap.
struct Harness {
	child: Option<Child>,
	/// Its input, until the session closes it.
	input: Option<SyncSender<Batch>>,
	/// Number of output streams still open.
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
	// A client that stopped reading has gone as surely as one that closed
	// its input, so both end the session the same way.
	let mut client_reads = true;
	// Once the client is gone, the harness has until this deadline to
	// finish and exit.
	let mut ending: Option<Instant> = None;
	let result = loop {
		if ending.is_some_and(|deadline| Instant::now() >= deadline) {
			break Ok(());
		}
		if !client_reads {
			// Nothing reads what the harness still writes.
			pending.take();
		}
		let input = tokio::select! {
			() = shutdown_at(ending) => None,
			() = writes.closed(), if client_reads => {
				client_reads = false;
				Some(Input::ClientClosed)
			}
			request = requests.recv(), if client_open => Some(request.unwrap_or(Input::ClientClosed)),
			event = provider.recv(), if pending.is_empty() => event,
			permit = writes.reserve(), if client_reads && !pending.is_empty() => {
				// A refused permit is the closed writer the arm above reports.
				if let Ok(permit) = permit {
					permit.send(pending.take());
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
				ending.get_or_insert_with(|| Instant::now() + SHUTDOWN);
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
				match ended.child.as_mut().map(|child| wait_for_exit(child, deadline)) {
					None => agent.exited(None, ""),
					Some(Ok(status)) => agent.exited(status.code(), &ended.tail),
					Some(Err(error)) => {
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
	result.and_then(|()| match (agent.ended(), ending) {
		(Some(refusal), None) => Err(Error::AgentEnded(lines::flatten(&refusal.message))),
		_ => Ok(()),
	})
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
	match start {
		None => {}
		Some(Endpoint::Socket {
			path,
			hello,
			unavailable,
		}) => match std::os::unix::net::UnixStream::connect(path) {
			Ok(stream) => {
				stream
					.set_write_timeout(Some(SHUTDOWN))
					.map_err(Error::io("setting the agent write timeout"))?;
				let reader = stream.try_clone().map_err(Error::io("opening the agent reader"))?;
				read_output(reader, send, "reading the agent socket", Overlong::EndsAdapter)?;
				lines.insert(0, hello);
				harness.replace(Harness {
					child: None,
					input: Some(writer(stream, send.clone())?),
					open: 1,
					tail: String::new(),
				});
			}
			Err(error) => {
				let detail = match error.kind() {
					io::ErrorKind::NotFound | io::ErrorKind::ConnectionRefused => unavailable.to_owned(),
					_ => format!("the agent's socket could not be reached: {error}"),
				};
				client.extend(agent.failed(Refusal::new(rpc::INTERNAL_ERROR, detail)).client);
			}
		},
		Some(Endpoint::Process(start)) => {
			let spawned = Prepare::all(&start.prepare)
				.map_err(|reason| format!("could not be prepared: {reason}"))
				.and_then(|()| spawn(&start).map_err(|error| format!("did not start: {error}")));
			match spawned {
				Ok(mut child) => {
					let (input, out, err) = (child.stdin.take(), child.stdout.take(), child.stderr.take());
					// The loop owns the child before a worker can fail to start.
					let running = harness.insert(Harness {
						child: Some(child),
						input: None,
						open: 2,
						tail: String::new(),
					});
					if let (Some(out), Some(err)) = (out, err) {
						read_output(out, send, "reading harness stdout", Overlong::Scanned)?;
						let errs = send.clone();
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
					running.input = input.map(|input| writer(input, send.clone())).transpose()?;
				}
				Err(reason) => {
					let program = start.program.to_string_lossy();
					let detail = format!("{program} {reason}");
					client.extend(agent.failed(Refusal::new(rpc::INTERNAL_ERROR, detail)).client);
				}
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

fn read_output(
	stream: impl Read + Send + 'static,
	send: &lanes::Sender<Input>,
	context: &'static str,
	overlong: Overlong,
) -> Result<(), Error> {
	let events = send.clone();
	start_thread("starting the harness reader", move || {
		forward(
			BufReader::new(stream),
			&events,
			Input::Out,
			Input::OutClosed,
			context,
			overlong,
		)
	})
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

/// End a harness that outlived its deadline.
fn kill(harness: Harness) {
	let Some(mut child) = harness.child else { return };
	// best-effort: the harness may have exited since its last line.
	let _ = child.kill();
	// best-effort: reaping a killed child only keeps the process table tidy.
	let _ = child.wait();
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
