//! A stdio MCP server for one harness process. Its lifetime may span many
//! turns. File metadata only tells the client to refresh its list. The action
//! layer reads the current grant for every list and every invocation. The
//! server remembers the generation it last listed, and a call acts only when
//! that generation is the turn's.
use super::{
	Declined, Error, act, failure_line,
	harness::{CALL_WAIT_LIMIT, acp::rpc},
	runner::MAX_LINE_BYTES,
};
use serde_json::{Value, json};
use std::{
	collections::VecDeque,
	io::{self, Write},
	os::fd::AsFd,
	os::unix::fs::MetadataExt,
	time::Instant,
};
use tokio::sync::mpsc;

/// The most calls that wait behind the running one. A call that arrives to a
/// full queue is refused without acting.
const MAX_WAITING_CALLS: usize = 16;

/// Atomic replacement may keep the same length and second of modification.
#[derive(PartialEq)]
struct Stamp {
	inode: u64,
	seconds: i64,
	nanos: i64,
}

fn stamp() -> Option<Stamp> {
	let metadata = std::fs::symlink_metadata(std::env::var_os(act::TURN_FILE)?).ok()?;
	Some(Stamp {
		inode: metadata.ino(),
		seconds: metadata.mtime(),
		nanos: metadata.mtime_nsec(),
	})
}

enum Phase {
	New,
	Initializing,
	Ready {
		stamp: Option<Stamp>,
		/// The generation of the live turn the last list followed.
		listed: Option<String>,
	},
}

impl Phase {
	#[cfg(test)]
	fn ready() -> Self {
		Self::Ready {
			stamp: None,
			listed: None,
		}
	}

	fn answer(&mut self, raw: &[u8], calls: &mut Calls, arrived: Instant) -> Option<String> {
		let Ok(request) = serde_json::from_slice::<Value>(raw) else {
			return Some(rpc::error(
				&Value::Null,
				rpc::PARSE_ERROR,
				"Expected one JSON object per line",
			));
		};
		let Some(method) = request.get("method").and_then(Value::as_str) else {
			if request.get("result").is_some() || request.get("error").is_some() {
				return None;
			}
			return Some(rpc::error(&Value::Null, rpc::INVALID_REQUEST, "Missing method"));
		};
		if request["jsonrpc"] != "2.0" {
			return Some(rpc::error(&Value::Null, rpc::INVALID_REQUEST, "Expected JSON-RPC 2.0"));
		}
		let Some(id) = request.get("id") else {
			if method == "notifications/initialized" && matches!(self, Self::Initializing) {
				*self = Self::Ready {
					stamp: stamp(),
					listed: None,
				};
			}
			// A client that cancels a call that has not started gets no reply for
			// it. A call that runs is never dropped, because it may be past its
			// commit point. Its client no longer waits, so the call stops waiting
			// on the session, takes its closing look, and answers what it found.
			// A cancel for an unknown id changes nothing. Notifications never
			// invoke tools, even if named tools/call.
			if method == "notifications/cancelled"
				&& let Some(target) = request["params"].get("requestId")
			{
				calls.waiting.retain(|waiting| waiting.request["id"] != *target);
				if let Some(running) = &calls.running
					&& running.id == *target
				{
					running.curtail.now();
				}
			}
			return None;
		};
		if !(id.is_string() || id.is_i64() || id.is_u64()) {
			return Some(rpc::error(
				&Value::Null,
				rpc::INVALID_REQUEST,
				"Expected an integer or string id",
			));
		}
		if request.get("params").is_some_and(|p| !p.is_object()) {
			return Some(rpc::error(id, rpc::INVALID_PARAMS, "Expected an object for params"));
		}
		let params = &request["params"];
		Some(match method {
			"ping" => rpc::result(id, json!({})),
			"initialize" if matches!(self, Self::New) => {
				// Match glowcap mcp's single-request revisions.
				let version = match params["protocolVersion"].as_str() {
					Some("2024-11-05") => "2024-11-05",
					Some(_) => "2025-06-18",
					None => return Some(rpc::error(id, rpc::INVALID_PARAMS, "Missing protocolVersion")),
				};
				*self = Self::Initializing;
				rpc::result(
					id,
					json!({
						"protocolVersion": version,
						"capabilities": {"tools": {"listChanged": true}},
						"serverInfo": {"name": "glowcap-rooms", "version": env!("CARGO_PKG_VERSION")},
					}),
				)
			}
			"initialize" => rpc::error(id, rpc::INVALID_REQUEST, "Already initialized"),
			_ if !matches!(self, Self::Ready { .. }) => {
				rpc::error(id, rpc::INVALID_REQUEST, "Complete initialization first")
			}
			"tools/list" => match act::catalog() {
				Ok(listing) => {
					if let Self::Ready { listed, .. } = self {
						*listed = listing.generation;
					}
					rpc::result(id, json!({"tools": listing.tools}))
				}
				Err(error) => rpc::error(id, rpc::INTERNAL_ERROR, &error.to_string()),
			},
			"tools/call" if calls.waiting.len() >= MAX_WAITING_CALLS => busy(id),
			"tools/call" => {
				let Self::Ready { listed, .. } = self else {
					return Some(rpc::error(id, rpc::INVALID_REQUEST, "Complete initialization first"));
				};
				calls.waiting.push_back(Waiting {
					request,
					listed: listed.clone(),
					arrived,
				});
				return None;
			}
			_ => rpc::error(id, rpc::METHOD_NOT_FOUND, "Unknown method"),
		})
	}
}

type Reply = std::pin::Pin<Box<dyn std::future::Future<Output = String>>>;

/// The `tools/call` that runs: its request id, the curtailing that ends its
/// wait when its client cancels it, and the future that answers it.
struct Call {
	id: Value,
	curtail: act::Curtail,
	reply: Reply,
}

/// A `tools/call` the server has accepted and not yet started. It acts for
/// the generation listed when it arrived.
struct Waiting {
	request: Value,
	listed: Option<String>,
	arrived: Instant,
}

/// The calls of one client: the one that runs, and those that wait their
/// turn in arrival order.
#[derive(Default)]
struct Calls {
	running: Option<Call>,
	waiting: VecDeque<Waiting>,
}

/// What a pump needs from its surroundings, so a test supplies its own.
struct Host<'a> {
	write: &'a mut dyn FnMut(&str) -> Result<(), Error>,
	now: &'a dyn Fn() -> Instant,
	start: &'a dyn Fn(Value, Option<String>, act::Curtailed) -> Reply,
}

/// The reply that tells the model a call did not act because the server was
/// busy, in the shape every other refusal has.
fn busy(id: &Value) -> String {
	tool_reply(id, true, &failure_line(&Error::Declined(Declined::Busy)))
}

fn tool_reply(id: &Value, failed: bool, result: &Value) -> String {
	rpc::result(
		id,
		json!({"content":[{"type":"text", "text":result.to_string()}], "isError":failed}),
	)
}

async fn call(request: Value, listed: Option<String>, curtailed: act::Curtailed) -> String {
	let id = &request["id"];
	let params = &request["params"];
	let Some(name) = params["name"].as_str().filter(|s| !s.is_empty()) else {
		return rpc::error(id, rpc::INVALID_PARAMS, "Missing tool name");
	};
	let empty = json!({});
	let args = params.get("arguments").unwrap_or(&empty);
	if !args.is_object() {
		return rpc::error(id, rpc::INVALID_PARAMS, "Expected an object for arguments");
	}
	let (failed, result) = match act::call_tool(name, args, listed.as_deref(), curtailed).await {
		Ok(result) => (false, result),
		Err(error) => (true, failure_line(&error)),
	};
	tool_reply(id, failed, &result)
}

enum Input {
	Line(Vec<u8>),
	/// A line past the size limit. The reader discards it through its newline.
	Oversized,
	Refresh,
}

// Watch the parent so that atomic replacement keeps the watch attached.
// Discovery is a hint. Every call reads the actual turn independently.
#[cfg(target_os = "linux")]
fn watch() -> Option<nix::sys::inotify::Inotify> {
	use nix::sys::inotify::{AddWatchFlags as Flags, InitFlags, Inotify};
	let path = std::path::PathBuf::from(std::env::var_os(act::TURN_FILE)?);
	let events = Inotify::init(InitFlags::IN_NONBLOCK | InitFlags::IN_CLOEXEC).ok()?;
	events
		.add_watch(
			path.parent()?,
			Flags::IN_MOVED_TO | Flags::IN_DELETE | Flags::IN_MOVE_SELF,
		)
		.ok()?;
	Some(events)
}

/// One blocking reader waits on both descriptors, even mid-frame. Where
/// directory watches are unavailable, sample the stamp on a short timeout.
fn read(send: &mpsc::Sender<io::Result<Input>>) -> io::Result<()> {
	use nix::poll::{PollFd, PollFlags, PollTimeout, poll};
	let stdin = io::stdin();
	let mut line = Vec::new();
	let mut skipping = false;
	let mut buffer = [0; 8192];
	#[cfg(target_os = "linux")]
	let mut directory = watch();
	loop {
		let mut descriptors = vec![PollFd::new(stdin.as_fd(), PollFlags::POLLIN)];
		#[cfg(target_os = "linux")]
		if let Some(events) = &directory {
			descriptors.push(PollFd::new(events.as_fd(), PollFlags::POLLIN));
		}
		let timeout = if descriptors.len() == 1 {
			PollTimeout::from(200u16)
		} else {
			PollTimeout::NONE
		};
		match poll(&mut descriptors, timeout) {
			Err(nix::errno::Errno::EINTR) => continue,
			result => result?,
		};
		let input = descriptors[0].any() == Some(true);
		let refresh = descriptors.len() == 1 || descriptors.get(1).is_some_and(|fd| fd.any() == Some(true));
		drop(descriptors);
		#[cfg(target_os = "linux")]
		if refresh && let Some(events) = &directory {
			use nix::sys::inotify::AddWatchFlags as Flags;
			if !events.read_events().is_ok_and(|batch| {
				!batch
					.iter()
					.any(|event| event.mask.intersects(Flags::IN_IGNORED | Flags::IN_MOVE_SELF))
			}) {
				directory = None;
			}
		}
		if refresh && send.blocking_send(Ok(Input::Refresh)).is_err() {
			return Ok(());
		}
		if !input {
			continue;
		}
		let count = match nix::unistd::read(&stdin, &mut buffer) {
			Err(nix::errno::Errno::EINTR) => continue,
			result => result?,
		};
		if count == 0 {
			return if line.is_empty() {
				Ok(())
			} else {
				Err(io::Error::new(io::ErrorKind::UnexpectedEof, "Unterminated MCP line"))
			};
		}
		for part in buffer[..count].split_inclusive(|byte| *byte == b'\n') {
			if skipping {
				skipping = !part.ends_with(b"\n");
				continue;
			}
			if line.len() + part.len() > MAX_LINE_BYTES + 1 {
				line.clear();
				skipping = !part.ends_with(b"\n");
				if send.blocking_send(Ok(Input::Oversized)).is_err() {
					return Ok(());
				}
				continue;
			}
			line.extend_from_slice(part);
			if line.ends_with(b"\n") && send.blocking_send(Ok(Input::Line(std::mem::take(&mut line)))).is_err() {
				return Ok(());
			}
		}
	}
}

fn requests() -> Result<mpsc::Receiver<io::Result<Input>>, Error> {
	let (send, recv) = mpsc::channel(1);
	std::thread::Builder::new()
		.spawn(move || {
			if let Err(error) = read(&send) {
				// tolerant: the send fails only once the server has stopped
				// reading requests, and then nothing is left to tell.
				let _ = send.blocking_send(Err(error));
			}
		})
		.map_err(Error::io("starting the MCP reader"))?;
	Ok(recv)
}

/// Keep discovery and pings responsive during an action. Calls run one at a
/// time in the order they arrive. A call
/// starts only if it has waited no longer than [`CALL_WAIT_LIMIT`], which
/// keeps its result inside the client's tool timeout. A call that waited
/// longer, or that arrives to a full queue, is refused without acting. A
/// client that cancels the call that runs ends its wait: the call takes its
/// closing look at the session and answers what it found.
pub async fn serve() -> Result<(), Error> {
	let mut requests = requests()?;
	pump(
		&mut requests,
		&mut Phase::New,
		&mut Calls::default(),
		Host {
			write: &mut |line| write(line),
			now: &Instant::now,
			start: &|request, listed, curtailed| Box::pin(call(request, listed, curtailed)),
		},
	)
	.await
}

/// Answer the client until its input ends or fails. Either way, the running
/// call's result is written, and then each waiting call is answered busy, in
/// order, because none of them started. When a write fails, the running call
/// still finishes, because dropping it between its commit point and its send
/// would abandon an action. Its result is discarded, no waiting call starts,
/// and the write's error returns.
async fn pump(
	requests: &mut mpsc::Receiver<io::Result<Input>>,
	phase: &mut Phase,
	calls: &mut Calls,
	host: Host<'_>,
) -> Result<(), Error> {
	loop {
		while calls.running.is_none() {
			let Some(next) = calls.waiting.pop_front() else {
				break;
			};
			if (host.now)().saturating_duration_since(next.arrived) > CALL_WAIT_LIMIT {
				(host.write)(&busy(&next.request["id"]))?;
			} else {
				let (curtail, curtailed) = act::curtailing();
				calls.running = Some(Call {
					id: next.request["id"].clone(),
					curtail,
					reply: (host.start)(next.request, next.listed, curtailed),
				});
			}
		}
		let line = tokio::select! {
			request = requests.recv() => {
				let raw = match request {
					Some(Ok(raw)) => raw,
					ended => {
						if let Some(call) = calls.running.take() {
							(host.write)(&call.reply.await)?;
						}
						while let Some(next) = calls.waiting.pop_front() {
							(host.write)(&busy(&next.request["id"]))?;
						}
						return match ended {
							Some(Err(error)) => Err(Error::io("reading the MCP client")(error)),
							_ => Ok(()),
						};
					}
				};
				match raw {
					Input::Line(raw) => {
						let Some(reply) = phase.answer(&raw, calls, (host.now)()) else {continue};
						reply
					}
					Input::Oversized => rpc::error(&Value::Null, rpc::PARSE_ERROR, "The line is too long"),
					Input::Refresh => {
						let Phase::Ready { stamp: previous, .. } = &mut *phase else { continue };
						let current = stamp();
						if current == *previous {continue}
						*previous = current;
						rpc::notification("notifications/tools/list_changed", json!({}))
					}
				}
			}
			reply = async {
				match calls.running.as_mut() {
					Some(call) => (&mut call.reply).await,
					None => std::future::pending().await,
				}
			} => {
				calls.running = None;
				reply
			}
		};
		if let Err(error) = (host.write)(&line) {
			if let Some(call) = calls.running.take() {
				// The client cannot take its result, and the action is done
				// when the call returns.
				drop(call.reply.await);
			}
			return Err(error);
		}
	}
}

fn write(line: &str) -> Result<(), Error> {
	let mut stdout = io::stdout().lock();
	stdout
		.write_all(line.as_bytes())
		.and_then(|()| stdout.flush())
		.map_err(Error::io("writing to the MCP client"))
}

#[cfg(test)]
mod tests;
