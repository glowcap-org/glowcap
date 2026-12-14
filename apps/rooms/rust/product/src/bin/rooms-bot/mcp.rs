//! A stdio MCP server for one harness process. Its lifetime may span many
//! turns. File metadata only tells the client to refresh its list. The action
//! layer reads the current grant for every list and every invocation.
use super::{Error, act, failure_line, harness::acp::rpc, runner::MAX_LINE_BYTES};
use serde_json::{Value, json};
use std::{
	io::{self, Write},
	os::fd::AsFd,
	os::unix::fs::MetadataExt,
};
use tokio::sync::mpsc;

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
	Ready(Option<Stamp>),
}

impl Phase {
	fn answer(&mut self, raw: &[u8], running: &mut Option<Call>) -> Option<String> {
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
				*self = Self::Ready(stamp());
			}
			// Notifications never invoke tools, even if named tools/call.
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
			_ if !matches!(self, Self::Ready(_)) => {
				rpc::error(id, rpc::INVALID_REQUEST, "Complete initialization first")
			}
			"tools/list" => match act::catalog() {
				Ok(tools) => rpc::result(id, json!({"tools": tools})),
				Err(error) => rpc::error(id, rpc::INTERNAL_ERROR, &error.to_string()),
			},
			"tools/call" if running.is_some() => rpc::error(
				id,
				rpc::INTERNAL_ERROR,
				"A Rooms action is still running. Wait for its result before trying again.",
			),
			"tools/call" => {
				*running = Some(Box::pin(call(request)));
				return None;
			}
			_ => rpc::error(id, rpc::METHOD_NOT_FOUND, "Unknown method"),
		})
	}
}

type Call = std::pin::Pin<Box<dyn std::future::Future<Output = String>>>;

async fn call(request: Value) -> String {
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
	let (failed, result) = match act::call_tool(name, args).await {
		Ok(result) => (false, result),
		Err(error) => (true, failure_line(&error)),
	};
	rpc::result(
		id,
		json!({"content":[{"type":"text", "text":result.to_string()}], "isError":failed}),
	)
}

enum Input {
	Line(Vec<u8>),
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
			if line.len() + part.len() > MAX_LINE_BYTES + 1 {
				return Err(io::Error::new(io::ErrorKind::InvalidData, "Oversized MCP line"));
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
				let _ = send.blocking_send(Err(error));
			}
		})
		.map_err(Error::io("starting the MCP reader"))?;
	Ok(recv)
}

/// Keep discovery and pings responsive during an action. Never queue a
/// second effect behind a slow one that could outlive the client's timeout.
pub async fn serve() -> Result<(), Error> {
	let mut requests = requests()?;
	let mut phase = Phase::New;
	let mut running: Option<Call> = None;
	loop {
		let line = tokio::select! {
			request = requests.recv() => {
				let Some(raw) = request else {
					if let Some(call) = running.take() {
						write(&call.await)?;
					}
					return Ok(());
				};
				match raw.map_err(Error::io("reading the MCP client"))? {
					Input::Line(raw) => {
						let Some(reply) = phase.answer(&raw, &mut running) else {continue};
						reply
					}
					Input::Refresh => {
						let Phase::Ready(previous) = &mut phase else { continue };
						let current = stamp();
						if current == *previous {continue}
						*previous = current;
						rpc::notification("notifications/tools/list_changed", json!({}))
					}
				}
			}
			reply = async {
				match running.as_mut() {
					Some(call) => call.await,
					None => std::future::pending().await,
				}
			} => {
				running = None;
				reply
			}
		};
		write(&line)?;
	}
}

fn write(line: &str) -> Result<(), Error> {
	let mut stdout = io::stdout().lock();
	stdout
		.write_all(line.as_bytes())
		.and_then(|()| stdout.flush())
		.map_err(Error::io("writing to the MCP client"))
}
