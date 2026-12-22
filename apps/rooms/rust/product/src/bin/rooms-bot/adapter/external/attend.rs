//! One socket per bot. Adapters keep a connection for the life of a session.
//! Each step, thought, or answer uses a short connection and waits for its
//! own session to acknowledge the request. A failure names no turn and goes
//! to every session. Only the adapter decides whether a turn is live.
//!
//! Whoever can reach the socket can prompt the agent and answer as the bot.
//! Its directory is the owner's alone, and that is the whole of who may.

use super::{INVALID, MAX_TEXT_BYTES, OVER, TAKEN, socket_of, turn_of};
use crate::bot::{
	act::TURN_ENVIRONMENT,
	error::{Declined, Error},
	nonce,
	request::Request,
	runner::MAX_LINE_BYTES,
	store,
};
use serde_json::{Map, Value, json};
use std::{
	collections::BTreeMap,
	fs::TryLockError,
	io::{BufRead, BufReader, ErrorKind, Read, Write},
	os::unix::{
		fs::{DirBuilderExt, FileTypeExt, PermissionsExt},
		net::{UnixListener, UnixStream},
	},
	path::Path,
	sync::{Arc, Mutex, MutexGuard, PoisonError, mpsc},
	time::Duration,
};

/// How long a step or an answer waits for the plug's result.
const RESULT_WAIT: Duration = Duration::from_secs(10);
pub(super) const NOBODY_ATTENDS: &str = "no agent attends this bot. Run glowcap apps rooms bot attend --dir <bot directory> in the agent that answers for it, then send the message again";
/// The longest request the socket's holder reads: a full step or answer
/// with every byte of its text escaped, and its other members.
const MAX_REQUEST_BYTES: usize = 6 * MAX_TEXT_BYTES + 4096;
/// The answer to a connection the listener has no room for, which had no
/// effect.
const BUSY: &str = "busy";
/// Why a request that names no turn is refused.
const NO_ID: &str = "--id names no turn. Use the id the prompt named";

/// Dropping a session wakes exactly the commands waiting on it. Socket
/// writes never hold the shared map locked.
struct Session {
	writer: Arc<Mutex<UnixStream>>,
	waiting: BTreeMap<u64, mpsc::Sender<Value>>,
	requests: u64,
}
type Shared = Arc<Mutex<BTreeMap<String, Session>>>;

fn locked<T>(lock: &Mutex<T>) -> MutexGuard<'_, T> {
	lock.lock().unwrap_or_else(PoisonError::into_inner)
}

fn write_line(mut to: &UnixStream, value: &Value) -> std::io::Result<()> {
	let mut bytes = serde_json::to_vec(value)?;
	bytes.push(b'\n');
	to.write_all(&bytes)
}

/// Losing the output reader ends attendance. Each adapter observes EOF.
fn say(value: &Value) {
	let mut out = std::io::stdout().lock();
	if writeln!(out, "{value}").and_then(|()| out.flush()).is_err() {
		// best-effort: with no reader left, the exit status is what remains.
		let _ = writeln!(std::io::stderr(), "bot attend: nothing reads its output, so it stopped");
		std::process::exit(1);
	}
}

/// The bot directory is supplied by its owner. Refuse links in either
/// derived directory before changing permissions or removing a stale socket.
fn private_directory(directory: &Path) -> std::io::Result<std::fs::File> {
	let mut builder = std::fs::DirBuilder::new();
	builder.mode(0o700).recursive(true);
	for path in directory.parent().into_iter().chain([directory]) {
		builder.create(path)?;
		if !path.symlink_metadata()?.is_dir() {
			return Err(std::io::ErrorKind::NotADirectory.into());
		}
	}
	let lock = std::fs::File::open(directory)?;
	lock.set_permissions(std::fs::Permissions::from_mode(0o700))?;
	Ok(lock)
}

/// Hold the socket and write each prompt and stop for the agent.
pub fn attend(request: &Request) -> Result<(), Error> {
	request.only(&[])?;
	let socket = socket_of(&store::directory(&request.state)?);
	let directory = socket.parent().unwrap_or(Path::new("."));
	let lock = private_directory(directory).map_err(Error::io("keeping the external agent's directory private"))?;
	match lock.try_lock() {
		Ok(()) => {}
		Err(TryLockError::WouldBlock) => {
			return Err(Error::Usage(
				"another bot attend already holds this bot directory. One agent answers for a bot".into(),
			));
		}
		Err(TryLockError::Error(error)) => return Err(Error::io("locking the bot attend lock")(error)),
	}
	// The lock is held, so a socket still here is one an earlier attend left.
	if std::fs::symlink_metadata(&socket).is_ok_and(|meta| meta.file_type().is_socket()) {
		std::fs::remove_file(&socket).map_err(Error::io("removing the socket an earlier bot attend left"))?;
	}
	let listener = UnixListener::bind(&socket).map_err(Error::io("holding the bot's agent socket"))?;
	say(&json!({"kind": "attending"}));
	let shared = Shared::default();
	// Room for every retained session and a command for each open turn.
	let slots = Arc::new(tokio::sync::Semaphore::new(
		crate::bot::conversations::MAX_CONVERSATIONS + crate::bot::ledger::MAX_OPEN,
	));
	for stream in listener.incoming() {
		let stream = match stream {
			Ok(stream) => stream,
			// A peer that left before it was accepted ends nothing here.
			Err(error) if matches!(error.kind(), ErrorKind::ConnectionAborted | ErrorKind::Interrupted) => continue,
			Err(error) => return Err(Error::io("accepting at the bot's agent socket")(error)),
		};
		let Ok(slot) = slots.clone().try_acquire_owned() else {
			// best-effort: a peer that cannot read the refusal sees the close.
			let _ = stream
				.set_write_timeout(Some(RESULT_WAIT))
				.and_then(|()| write_line(&stream, &json!({BUSY: true})));
			continue;
		};
		let shared = shared.clone();
		std::thread::Builder::new()
			.spawn(move || {
				let _slot = slot;
				if let Err(error) = serve(&stream, &shared) {
					// The agent reads this stream, so a failure it can act on goes there.
					say(&json!({"kind": "error", "error": error.to_string()}));
				}
			})
			.map_err(Error::io("starting a reader for the bot's agent socket"))?;
	}
	Ok(())
}

/// A partial last line is never a command, even if it parses as JSON.
fn frame(reader: &mut impl BufRead, limit: usize) -> std::io::Result<Option<Value>> {
	let mut bytes = Vec::new();
	let n = reader.take(limit as u64 + 1).read_until(b'\n', &mut bytes)?;
	if n == 0 {
		return Ok(None);
	}
	if n > limit || bytes.last() != Some(&b'\n') {
		return Err(std::io::ErrorKind::InvalidData.into());
	}
	Ok(Some(serde_json::from_slice(&bytes)?))
}

fn serve(stream: &UnixStream, shared: &Shared) -> Result<(), Error> {
	let socket_error = |error| Error::io("serving the bot's agent socket")(error);
	stream
		.set_write_timeout(Some(RESULT_WAIT))
		.and_then(|()| stream.set_read_timeout(Some(RESULT_WAIT)))
		.map_err(socket_error)?;
	let mut reader = BufReader::new(stream);
	let Some(mut first) = frame(&mut reader, MAX_REQUEST_BYTES).map_err(socket_error)? else {
		return Ok(());
	};
	let Some(Value::Object(environment)) = first.get_mut("hello") else {
		return write_line(stream, &requested(shared, first)).map_err(socket_error);
	};
	environment.retain(|name, value| TURN_ENVIRONMENT.contains(&name.as_str()) && value.is_string());
	stream.set_read_timeout(None).map_err(socket_error)?;
	let key = nonce::hex()?;
	let writer = stream.try_clone().map_err(socket_error)?;
	locked(shared).insert(
		key.clone(),
		Session {
			writer: Arc::new(Mutex::new(writer)),
			waiting: BTreeMap::new(),
			requests: 0,
		},
	);
	// Publish the key only after commands can reach it. Clean up even if the
	// adapter disconnects before reading its acknowledgement.
	let served = write_line(stream, &json!({"connected": key}))
		.and_then(|()| session_lines(&mut reader, shared, &key, &first["hello"]));
	locked(shared).remove(&key);
	served.map_err(socket_error)
}

fn session_lines(reader: &mut impl BufRead, shared: &Shared, key: &str, environment: &Value) -> std::io::Result<()> {
	while let Some(mut line) = frame(reader, MAX_LINE_BYTES)? {
		if let Some(shown) = line.get_mut("show").filter(|value| value.is_object()) {
			if shown["kind"] == "prompt" {
				shown["env"] = environment.clone();
			}
			say(shown);
		} else if let Some(result) = line.get_mut("result")
			&& let Some(number) = result["request"].as_u64()
			&& let Some(waiting) = locked(shared)
				.get_mut(key)
				.and_then(|session| session.waiting.remove(&number))
		{
			// best-effort: a command that stopped waiting reads no result.
			let _ = waiting.send(result.take());
		}
	}
	Ok(())
}

/// Hand one request to the session its turn names and wait for the plug's
/// result. With no result, the answer names no outcome, and the command
/// reads that as unknown.
fn requested(shared: &Shared, request: Value) -> Value {
	if request["verb"] == "fail" {
		return failed(shared, &request);
	}
	let Some((key, _)) = request["id"].as_str().and_then(turn_of) else {
		return json!({INVALID: NO_ID});
	};
	let key = key.to_owned();
	routed(shared, &key, request)
}

/// Hand a failure to every session, since it names no turn. It is taken
/// when any session had a turn under way, and over when none had. Any other
/// result is the first one read.
fn failed(shared: &Shared, request: &Value) -> Value {
	let keys: Vec<String> = locked(shared).keys().cloned().collect();
	let mut other = None;
	let mut taken = false;
	for key in keys {
		let result = routed(shared, &key, request.clone());
		if result[TAKEN] == json!(true) {
			taken = true;
		} else if result[OVER] != json!(true) {
			other.get_or_insert(result);
		}
	}
	match other {
		_ if taken => json!({TAKEN: true}),
		Some(other) => other,
		None => json!({OVER: true}),
	}
}

/// Hand one request to the session `key` names and wait for its result.
fn routed(shared: &Shared, key: &str, mut request: Value) -> Value {
	let (result, sent) = mpsc::channel();
	let (number, writer) = {
		let mut routes = locked(shared);
		let Some(session) = routes.get_mut(key) else {
			return json!({OVER: true});
		};
		session.requests += 1;
		let number = session.requests;
		session.waiting.insert(number, result);
		(number, session.writer.clone())
	};
	request["request"] = json!(number);
	let written = {
		let writer = locked(&writer);
		if write_line(&writer, &request).is_ok() {
			true
		} else {
			// best-effort: prevent a partial frame from joining a later command.
			let _ = writer.shutdown(std::net::Shutdown::Both);
			false
		}
	};
	if written && let Ok(answer) = sent.recv_timeout(RESULT_WAIT) {
		return answer;
	}
	if let Some(session) = locked(shared).get_mut(key) {
		session.waiting.remove(&number);
	}
	json!({})
}

/// `bot step`, `bot thought`, or `bot answer`: send it for the turn `--id`
/// names and report what the plug did. `bot fail` names no turn, and
/// succeeds when no turn is under way, so an agent can run it whenever it
/// stops.
pub fn send(request: &Request) -> Result<(), Error> {
	let fails = request.verb == "fail";
	request.only(if fails {
		&["text"]
	} else {
		&["id", "title", "text", "failed"]
	})?;
	let id = match request.single("id")? {
		Some(id) => Some(id),
		None if fails => None,
		None => {
			return Err(Error::Usage(format!(
				"{} needs --id, the id the prompt named",
				request.verb
			)));
		}
	};
	let text = match request.single("text")? {
		Some("-") => {
			// One byte past the limit shows a longer text without reading it all.
			let mut text = Vec::new();
			std::io::stdin()
				.lock()
				.take(MAX_TEXT_BYTES as u64 + 1)
				.read_to_end(&mut text)
				.map_err(Error::io("reading the text from standard input"))?;
			if text.len() > MAX_TEXT_BYTES {
				return Err(Error::Usage(super::TOO_LONG.into()));
			}
			String::from_utf8(text).map_err(|_| Error::Usage("the text on standard input is not UTF-8".into()))?
		}
		Some(text) => text.to_owned(),
		None => String::new(),
	};
	let title = request.single("title")?;
	if text.len() + title.map_or(0, str::len) > MAX_TEXT_BYTES {
		return Err(Error::Usage(super::TOO_LONG.into()));
	}
	let mut line = json!({"verb": request.verb});
	if let Some(id) = id {
		line["id"] = json!(id);
	}
	line["text"] = Value::String(text);
	if let Some(title) = title {
		line["title"] = json!(title);
	}
	if request.named.contains_key("failed") {
		line["failed"] = json!(true);
	}
	let socket = socket_of(&store::directory(&request.state)?);
	let stream = match UnixStream::connect(&socket) {
		Ok(stream) => stream,
		// With nothing attending, there is no turn left to fail.
		Err(error) if fails && matches!(error.kind(), ErrorKind::NotFound | ErrorKind::ConnectionRefused) => {
			return Ok(());
		}
		Err(error) => return Err(connect_error(error)),
	};
	let unknown = |_| Error::Declined(Declined::Unheard);
	stream
		.set_write_timeout(Some(RESULT_WAIT))
		.and_then(|()| stream.set_read_timeout(Some(RESULT_WAIT * 2)))
		.map_err(Error::io("setting the command timeout"))?;
	write_line(&stream, &line).map_err(unknown)?;
	let answer = frame(&mut BufReader::new(stream), MAX_REQUEST_BYTES)
		.map_err(unknown)?
		.unwrap_or_default();
	if answer[TAKEN] == json!(true) {
		Ok(())
	} else if answer[OVER] == json!(true) {
		if fails {
			return Ok(());
		}
		Err(Error::Declined(Declined::NoTurn))
	} else if let Some(why) = answer[INVALID].as_str() {
		Err(Error::Usage(why.to_owned()))
	} else if answer[BUSY] == json!(true) {
		Err(Error::Declined(Declined::Busy))
	} else {
		// The plug's result never came, so it may have taken this.
		Err(Error::Declined(Declined::Unheard))
	}
}

fn connect_error(error: std::io::Error) -> Error {
	match error.kind() {
		ErrorKind::NotFound | ErrorKind::ConnectionRefused => Error::NotReady(
			"no bot attend holds this bot directory, so no turn is under way. Start bot attend first".into(),
		),
		_ => Error::io("connecting to the bot's agent socket")(error),
	}
}

/// Only the bot's turn variables cross the socket.
pub(super) fn hello() -> String {
	let environment: Map<String, Value> = TURN_ENVIRONMENT
		.iter()
		.filter_map(|name| Some(((*name).to_owned(), json!(std::env::var(name).ok()?))))
		.collect();
	crate::bot::harness::lines::line(&json!({"hello": environment}))
}

#[cfg(test)]
mod tests {
	use super::*;

	#[test]
	fn a_result_belongs_to_its_connection_even_when_request_numbers_repeat() {
		let routes = Shared::default();
		let (reply, received) = mpsc::channel();
		let (writer, _reader) = UnixStream::pair().unwrap();
		locked(&routes).insert(
			"first".into(),
			Session {
				writer: Arc::new(Mutex::new(writer)),
				waiting: BTreeMap::from([(1, reply)]),
				requests: 1,
			},
		);
		let deliver = |key: &str, taken: bool| {
			let bytes = format!("{}\n", json!({"result":{"request":1,"taken":taken}}));
			session_lines(&mut bytes.as_bytes(), &routes, key, &Value::Null).unwrap();
		};
		deliver("second", false);
		deliver("first", true);
		assert_eq!(received.try_recv().unwrap()["taken"], true);
	}

	#[test]
	fn a_command_reaches_the_session_its_turn_names_and_reads_the_plugs_result() {
		let shared = Shared::default();
		let served = |shared: &Shared| {
			let (ours, theirs) = UnixStream::pair().unwrap();
			let shared = shared.clone();
			(ours, std::thread::spawn(move || serve(&theirs, &shared).unwrap()))
		};
		let (session, session_served) = served(&shared);
		let mut lines = BufReader::new(session.try_clone().unwrap());
		let mut line = || frame(&mut lines, MAX_REQUEST_BYTES).unwrap().unwrap();
		write_line(&session, &json!({"hello": {}})).unwrap();
		let key = line()["connected"].as_str().unwrap().to_owned();
		let (command, command_served) = served(&shared);
		write_line(
			&command,
			&json!({"verb": "answer", "id": format!("{key}.1"), "text": "done"}),
		)
		.unwrap();
		let request = line();
		assert_eq!(request["text"], "done");
		write_line(
			&session,
			&json!({"result": {"request": request["request"], TAKEN: true}}),
		)
		.unwrap();
		let answer = frame(&mut BufReader::new(&command), MAX_REQUEST_BYTES)
			.unwrap()
			.unwrap();
		assert_eq!(answer[TAKEN], true);
		command_served.join().unwrap();
		session.shutdown(std::net::Shutdown::Both).unwrap();
		session_served.join().unwrap();
		assert!(locked(&shared).is_empty());
	}

	#[test]
	fn a_command_for_no_turn_or_an_unknown_session_has_no_effect() {
		let shared = Shared::default();
		assert_eq!(requested(&shared, json!({"verb": "answer"})), json!({INVALID: NO_ID}));
		assert_eq!(requested(&shared, json!({"id": "gone.one"})), json!({INVALID: NO_ID}));
		assert_eq!(requested(&shared, json!({"id": "gone.1"})), json!({OVER: true}));
		assert!(locked(&shared).is_empty());
	}

	/// A session that answers each request it reads with `outcome`.
	fn answering(shared: &Shared, key: &str, outcome: &'static str) -> std::thread::JoinHandle<Value> {
		let (ours, theirs) = UnixStream::pair().unwrap();
		locked(shared).insert(
			key.into(),
			Session {
				writer: Arc::new(Mutex::new(ours)),
				waiting: BTreeMap::new(),
				requests: 0,
			},
		);
		let (shared, key) = (shared.clone(), key.to_owned());
		std::thread::spawn(move || {
			let request = frame(&mut BufReader::new(&theirs), MAX_REQUEST_BYTES).unwrap().unwrap();
			let bytes = format!(
				"{}\n",
				json!({"result": {"request": request["request"], outcome: true}})
			);
			session_lines(&mut bytes.as_bytes(), &shared, &key, &Value::Null).unwrap();
			request
		})
	}

	#[test]
	fn a_failure_reaches_every_session_and_is_taken_when_one_had_a_turn() {
		let shared = Shared::default();
		assert_eq!(requested(&shared, json!({"verb": "fail"})), json!({OVER: true}));
		let idle = answering(&shared, "idle", OVER);
		let working = answering(&shared, "working", TAKEN);
		assert_eq!(
			requested(&shared, json!({"verb": "fail", "text": "why"})),
			json!({TAKEN: true})
		);
		assert_eq!(idle.join().unwrap()["text"], "why");
		assert_eq!(working.join().unwrap()["verb"], "fail");
		let idle = answering(&shared, "idle", OVER);
		let also_idle = answering(&shared, "working", OVER);
		assert_eq!(requested(&shared, json!({"verb": "fail"})), json!({OVER: true}));
		idle.join().unwrap();
		also_idle.join().unwrap();
	}

	#[test]
	fn a_partial_or_oversized_frame_is_never_a_command() {
		let command = b"{}\n";
		assert!(frame(&mut &command[..2], 3).is_err());
		assert!(frame(&mut &command[..], 2).is_err());
		assert_eq!(frame(&mut &command[..], 3).unwrap(), Some(json!({})));
	}
}
