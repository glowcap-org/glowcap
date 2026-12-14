//! A stdio MCP server for one harness process. Its lifetime may span many
//! turns. File metadata only tells the client to refresh its list. The action
//! layer reads the current grant for every list and every invocation. The
//! server remembers the generation it last listed, and a call acts only when
//! that generation is the turn's.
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
				*self = Self::Ready {
					stamp: stamp(),
					listed: None,
				};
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
			"tools/call" if running.is_some() => rpc::result(
				id,
				json!({
					"content":[{"type":"text", "text":"A Rooms action is still running. Try again when it has finished."}],
					"isError":true,
				}),
			),
			"tools/call" => {
				let Self::Ready { listed, .. } = self else {
					return Some(rpc::error(id, rpc::INVALID_REQUEST, "Complete initialization first"));
				};
				*running = Some(Box::pin(call(request, listed.clone())));
				return None;
			}
			_ => rpc::error(id, rpc::METHOD_NOT_FOUND, "Unknown method"),
		})
	}
}

type Call = std::pin::Pin<Box<dyn std::future::Future<Output = String>>>;

async fn call(request: Value, listed: Option<String>) -> String {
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
	let (failed, result) = match act::call_tool(name, args, listed.as_deref()).await {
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
	pump(&mut requests, &mut Phase::New, &mut None, &mut |line| write(line)).await
}

/// Answer the client until its input ends or fails. Either way, the running
/// call's result is written before the loop returns.
async fn pump(
	requests: &mut mpsc::Receiver<io::Result<Input>>,
	phase: &mut Phase,
	running: &mut Option<Call>,
	write: &mut dyn FnMut(&str) -> Result<(), Error>,
) -> Result<(), Error> {
	loop {
		let line = tokio::select! {
			request = requests.recv() => {
				let raw = match request {
					Some(Ok(raw)) => raw,
					ended => {
						if let Some(call) = running.take() {
							write(&call.await)?;
						}
						return match ended {
							Some(Err(error)) => Err(Error::io("reading the MCP client")(error)),
							_ => Ok(()),
						};
					}
				};
				match raw {
					Input::Line(raw) => {
						let Some(reply) = phase.answer(&raw, running) else {continue};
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
				match running.as_mut() {
					Some(call) => call.await,
					None => std::future::pending().await,
				}
			} => {
				*running = None;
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

#[cfg(test)]
mod tests {
	use super::*;

	fn slow(result: &'static str) -> Call {
		Box::pin(async move {
			tokio::time::sleep(std::time::Duration::from_millis(50)).await;
			result.to_owned()
		})
	}

	#[test]
	fn a_second_call_while_one_runs_is_a_tool_error_the_model_reads() {
		let mut running = Some(slow("first"));
		let call = br#"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"say","arguments":{}}}"#;
		let reply = Phase::ready().answer(call, &mut running).unwrap();
		let reply: Value = serde_json::from_str(&reply).unwrap();
		assert_eq!(reply["id"], 7);
		assert!(reply.get("error").is_none(), "{reply}");
		assert_eq!(reply["result"]["isError"], true);
		assert_eq!(
			reply["result"]["content"][0]["text"],
			"A Rooms action is still running. Try again when it has finished."
		);
		assert!(running.is_some(), "the running call stays");
	}

	#[tokio::test]
	async fn a_reader_failure_still_writes_the_running_calls_result() {
		let (send, mut recv) = mpsc::channel(1);
		send.send(Err(io::Error::new(io::ErrorKind::InvalidData, "broken input")))
			.await
			.unwrap();
		let mut written = Vec::new();
		let ended = pump(&mut recv, &mut Phase::ready(), &mut Some(slow("result")), &mut |line| {
			written.push(line.to_owned());
			Ok(())
		})
		.await;
		assert!(ended.is_err());
		assert_eq!(written, ["result"]);
	}

	#[tokio::test]
	async fn an_oversized_line_gets_a_parse_error_and_the_next_request_is_answered() {
		let (send, mut recv) = mpsc::channel(4);
		send.send(Ok(Input::Oversized)).await.unwrap();
		send.send(Ok(Input::Line(br#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#.to_vec())))
			.await
			.unwrap();
		drop(send);
		let mut written = Vec::new();
		let mut phase = Phase::ready();
		pump(&mut recv, &mut phase, &mut None, &mut |line| {
			written.push(serde_json::from_str::<Value>(line).unwrap());
			Ok(())
		})
		.await
		.unwrap();
		assert_eq!(written[0]["error"]["code"], rpc::PARSE_ERROR);
		assert_eq!(written[0]["id"], Value::Null);
		assert_eq!(written[1]["id"], 1);
		assert!(written[1].get("result").is_some());
	}
}
