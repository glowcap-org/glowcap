//! One socket per bot. Adapters keep a connection for the life of a session.
//! Each command uses a short connection and waits for the plug's result. A
//! command that names a turn goes to that turn's session, and one that names
//! none goes to every session. Only the plug decides whether a turn is open.
//!
//! Whoever can reach the socket can prompt the agent and answer as the bot.
//! Its directory is the owner's alone, and that is the whole of who may.

use super::{INVALID, MAX_TEXT_BYTES, NO_ID, OVER, TAKEN, Verb, socket_of, turn_of};
use crate::bot::{
	act::TURN_ENVIRONMENT,
	error::{Declined, Error},
	nonce,
	request::Request,
	runner::MAX_LINE_BYTES,
	store,
};
use nix::{
	errno::Errno,
	poll::{PollFd, PollFlags, PollTimeout, poll},
};
use serde_json::{Map, Value, json};
use std::{
	collections::BTreeMap,
	fs::TryLockError,
	io::{BufRead, BufReader, ErrorKind, Read, Write},
	os::{
		fd::AsFd,
		unix::fs::{DirBuilderExt, FileTypeExt, PermissionsExt},
		unix::net::{UnixListener, UnixStream},
	},
	path::Path,
	sync::{Arc, Mutex, MutexGuard, PoisonError, mpsc},
	time::{Duration, Instant},
};

/// How long a command waits for the plug's result.
const RESULT_WAIT: Duration = Duration::from_secs(10);
pub(super) const NOBODY_ATTENDS: &str = "no agent attends this bot. Run glowcap apps rooms bot attend --dir <bot directory> in the agent that answers for it, then send the message again";
/// The longest request the socket's holder reads: a full command
/// with every byte of its text escaped, and its other members.
const MAX_REQUEST_BYTES: usize = 6 * MAX_TEXT_BYTES + 4096;
/// The answer to a connection the listener has no room for, which had no
/// effect.
const BUSY: &str = "busy";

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

/// Losing the output reader ends attendance. Each adapter observes EOF and
/// fails its open turn.
fn unread() -> ! {
	// best-effort: with no reader left, the exit status is what remains.
	let _ = writeln!(std::io::stderr(), "bot attend: nothing reads its output, so it stopped");
	std::process::exit(1)
}

fn say(value: &Value) {
	let mut out = std::io::stdout().lock();
	if writeln!(out, "{value}").and_then(|()| out.flush()).is_err() {
		unread();
	}
}

/// End attendance when the reader of a pipe or a terminal goes away, which
/// a write would only find at the next prompt. A file has no reader to lose.
fn watch_reader() -> std::io::Result<()> {
	std::thread::Builder::new().spawn(|| {
		let out = std::io::stdout();
		let mut reader = [PollFd::new(out.as_fd(), PollFlags::empty())];
		loop {
			let lost = match poll(&mut reader, PollTimeout::NONE) {
				Ok(_) => reader[0].revents().is_some_and(|seen| !seen.is_empty()),
				Err(error) => error != Errno::EINTR,
			};
			if lost {
				unread();
			}
		}
	})?;
	Ok(())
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
	watch_reader().map_err(Error::io("starting a watch on the reader of bot attend"))?;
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
	let writer = Arc::new(Mutex::new(stream.try_clone().map_err(socket_error)?));
	// The session is in the map before its key is published, so a command
	// can reach it, and the writer stays locked until then, so no command
	// reaches the plug before its key does. Clean up even if the adapter
	// disconnects before reading its acknowledgement.
	let connected = {
		let first = locked(&writer);
		locked(shared).insert(
			key.clone(),
			Session {
				writer: writer.clone(),
				waiting: BTreeMap::new(),
				requests: 0,
			},
		);
		write_line(&first, &json!({"connected": key}))
	};
	let served = connected.and_then(|()| session_lines(&mut reader, shared, &key, &first["hello"]));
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

/// Hand one request to the session its turn names, or to every session when
/// it names no turn, and wait for each plug's result. The answer is a result
/// that is neither taken nor over if any session gave one, since that is
/// the one to act on, then taken if any session took it, then over. With no
/// result, the answer names no outcome, and the command reads that as
/// unknown.
fn requested(shared: &Shared, mut request: Value) -> Value {
	let keys = match request["id"].as_str() {
		None => locked(shared).keys().cloned().collect(),
		Some(id) => match turn_of(id) {
			Some((key, _)) => vec![key.to_owned()],
			None => return json!({INVALID: NO_ID}),
		},
	};
	let sent: Vec<_> = keys
		.into_iter()
		.filter_map(|key| Some((sent(shared, &key, &mut request)?, key)))
		.collect();
	let until = Instant::now() + RESULT_WAIT;
	let rank = |result: &Value| match () {
		() if result[OVER] == json!(true) => 0,
		() if result[TAKEN] == json!(true) => 1,
		() => 2,
	};
	let mut answer = json!({OVER: true});
	for ((number, result), key) in sent {
		let result = result
			.recv_timeout(until.saturating_duration_since(Instant::now()))
			.unwrap_or_else(|_| {
				if let Some(session) = locked(shared).get_mut(&key) {
					session.waiting.remove(&number);
				}
				json!({})
			});
		if rank(&result) > rank(&answer) {
			answer = result;
		}
	}
	answer
}

/// Write one request to the session `key` names, numbered for that session,
/// and return where its result arrives. A request that was not written
/// gets no result.
fn sent(shared: &Shared, key: &str, request: &mut Value) -> Option<(u64, mpsc::Receiver<Value>)> {
	let (result, arrives) = mpsc::channel();
	let (number, writer) = {
		let mut routes = locked(shared);
		let session = routes.get_mut(key)?;
		session.requests += 1;
		session.waiting.insert(session.requests, result);
		(session.requests, session.writer.clone())
	};
	request["request"] = json!(number);
	let writer = locked(&writer);
	if write_line(&writer, request).is_err() {
		// best-effort: prevent a partial frame from joining a later command.
		let _ = writer.shutdown(std::net::Shutdown::Both);
		if let Some(session) = locked(shared).get_mut(key) {
			session.waiting.remove(&number);
		}
	}
	Some((number, arrives))
}

/// Send the agent's command and report what the plug did with it. A
/// failure succeeds when no turn is left to fail, so an agent can run it
/// whenever it stops.
pub fn send(verb: Verb, request: &Request) -> Result<(), Error> {
	request.only(verb.flags())?;
	let id = request.single("id")?;
	if id.is_none() && verb.flags().contains(&"id") {
		return Err(Error::Usage(format!(
			"{} needs --id, the id the prompt named",
			verb.name()
		)));
	}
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
	let mut line = json!({"verb": verb.name()});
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
		Err(error) => {
			return match error.kind() {
				// An agent that attended here and left has no turn to fail.
				// A directory nothing ever attended is a mistake to report.
				ErrorKind::ConnectionRefused if verb == Verb::Fail => Ok(()),
				ErrorKind::NotFound | ErrorKind::ConnectionRefused => Err(Error::NotReady(
					"no bot attend holds this bot directory, so no turn is open. Start bot attend first".into(),
				)),
				_ => Err(Error::io("connecting to the bot's agent socket")(error)),
			};
		}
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
		if verb == Verb::Fail {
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
		assert_eq!(requested(&shared, json!({"id": "gone.one"})), json!({INVALID: NO_ID}));
		assert_eq!(requested(&shared, json!({"id": "gone.1"})), json!({OVER: true}));
		assert!(locked(&shared).is_empty());
	}

	/// A session that answers the request it reads with `outcome`, or leaves
	/// without answering when there is none.
	fn session(shared: &Shared, key: &str, outcome: Option<&'static str>) -> std::thread::JoinHandle<Value> {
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
			let Some(outcome) = outcome else {
				locked(&shared).remove(&key);
				return request;
			};
			let bytes = format!(
				"{}\n",
				json!({"result": {"request": request["request"], outcome: true}})
			);
			session_lines(&mut bytes.as_bytes(), &shared, &key, &Value::Null).unwrap();
			request
		})
	}

	#[test]
	fn a_command_that_names_no_turn_reaches_every_session() {
		let shared = Shared::default();
		assert_eq!(requested(&shared, json!({"verb": "fail"})), json!({OVER: true}));
		let idle = session(&shared, "idle", Some(OVER));
		let working = session(&shared, "working", Some(TAKEN));
		assert_eq!(
			requested(&shared, json!({"verb": "fail", "text": "why"})),
			json!({"request": 1, TAKEN: true})
		);
		assert_eq!(idle.join().unwrap()["text"], "why");
		assert_eq!(working.join().unwrap()["verb"], "fail");
		let idle = session(&shared, "idle", Some(OVER));
		let also_idle = session(&shared, "working", Some(OVER));
		assert_eq!(requested(&shared, json!({"verb": "fail"}))[OVER], true);
		idle.join().unwrap();
		also_idle.join().unwrap();
	}

	#[test]
	fn a_session_that_gives_no_result_makes_the_answer_unknown_even_if_another_took_it() {
		let shared = Shared::default();
		let working = session(&shared, "working", Some(TAKEN));
		let left = session(&shared, "left", None);
		assert_eq!(requested(&shared, json!({"verb": "fail"})), json!({}));
		working.join().unwrap();
		left.join().unwrap();
	}

	#[test]
	fn a_partial_or_oversized_frame_is_never_a_command() {
		let command = b"{}\n";
		assert!(frame(&mut &command[..2], 3).is_err());
		assert!(frame(&mut &command[..], 2).is_err());
		assert_eq!(frame(&mut &command[..], 3).unwrap(), Some(json!({})));
	}
}
