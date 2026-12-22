//! One socket per bot. Adapters keep a connection for the life of a session.
//! Each command uses a short connection and waits for the plug's result. A
//! command that names a turn goes to that turn's session, and one that names
//! none goes to every session. Only the plug decides whether a turn is open.
//!
//! Whoever can reach the socket can prompt the agent and answer as the bot.
//! Its directory is the owner's alone, and that is the whole of who may.

use super::{
	socket_of,
	wire::{
		self, Command, MAX_REQUEST_BYTES, NO_COMMAND, NO_ID, Outcome, PROMPT, RESULT_WAIT, Reply, STOP, frame, turn_of,
		write_line,
	},
};
use crate::bot::{act::TURN_ENVIRONMENT, error::Error, nonce, request::Request, runner::MAX_LINE_BYTES, store};
use nix::{
	errno::Errno,
	poll::{PollFd, PollFlags, PollTimeout, poll},
};
use serde_json::{Map, Value, json};
use std::{
	collections::BTreeMap,
	fmt::Display,
	fs::TryLockError,
	io::{BufRead, BufReader, ErrorKind, Write},
	os::{
		fd::AsFd,
		unix::fs::{DirBuilderExt, FileTypeExt, PermissionsExt},
		unix::net::{UnixListener, UnixStream},
	},
	path::Path,
	sync::{Arc, Mutex, MutexGuard, PoisonError, mpsc},
	time::Instant,
};

pub(super) const NOBODY_ATTENDS: &str = "no agent attends this bot. Run glowcap apps rooms bot attend --dir <bot directory> in the agent that answers for it, then send the message again";

/// Dropping a session wakes exactly the commands waiting on it. Socket
/// writes never hold the shared map locked.
struct Session {
	writer: Arc<Mutex<UnixStream>>,
	waiting: BTreeMap<u64, mpsc::Sender<Outcome>>,
	requests: u64,
	/// The id of its open turn: the one the plug last showed a prompt for
	/// and has not ended since.
	open: Option<String>,
}

impl Session {
	fn new(writer: UnixStream) -> Self {
		Self {
			writer: Arc::new(Mutex::new(writer)),
			waiting: BTreeMap::new(),
			requests: 0,
			open: None,
		}
	}
}
type Shared = Arc<Mutex<BTreeMap<String, Session>>>;

fn locked<T>(lock: &Mutex<T>) -> MutexGuard<'_, T> {
	lock.lock().unwrap_or_else(PoisonError::into_inner)
}

/// Attendance ends when its output can no longer reach the agent. Each
/// adapter observes EOF and fails its open turn.
fn ended(why: impl Display) -> ! {
	// best-effort: with no reader left, the exit status is what remains.
	let _ = writeln!(std::io::stderr(), "bot attend: {why}, so it stopped");
	std::process::exit(1)
}

fn say(value: &Value) {
	let mut out = std::io::stdout().lock();
	if let Err(error) = writeln!(out, "{value}").and_then(|()| out.flush()) {
		ended(format_args!("writing its output failed ({error})"));
	}
}

/// End attendance when the reader of a pipe or a terminal goes away, which
/// a write would only find at the next prompt. A file has no reader to
/// lose, and where the system reports no loss the watch ends and the next
/// write finds it.
fn watch_reader() -> std::io::Result<()> {
	std::thread::Builder::new().spawn(|| {
		let out = std::io::stdout();
		let mut reader = [PollFd::new(out.as_fd(), PollFlags::empty())];
		loop {
			let seen = match poll(&mut reader, PollTimeout::NONE) {
				Ok(_) => reader[0].revents().unwrap_or(PollFlags::empty()),
				Err(Errno::EINTR) => continue,
				Err(_) => return,
			};
			if seen.intersects(PollFlags::POLLERR | PollFlags::POLLHUP) {
				ended("nothing reads its output");
			}
			if !seen.is_empty() {
				return;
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
				.and_then(|()| write_line(&stream, &Outcome::Busy.json()));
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
	let Some(environment) = wire::hello_of(&mut first) else {
		let heard = match serde_json::from_value::<Command>(first) {
			Ok(command) => requested(shared, &command),
			Err(_) => Some(Outcome::Invalid(NO_COMMAND.into())),
		};
		let answer = heard.map_or_else(|| json!({}), |outcome| outcome.json());
		return write_line(stream, &answer).map_err(socket_error);
	};
	environment.retain(|name, value| TURN_ENVIRONMENT.contains(&name.as_str()) && value.is_string());
	let environment = Value::Object(std::mem::take(environment));
	stream.set_read_timeout(None).map_err(socket_error)?;
	let key = nonce::hex()?;
	let session = Session::new(stream.try_clone().map_err(socket_error)?);
	// The session is in the map before its key is published, so a command
	// can reach it, and the writer stays locked until then, so no command
	// reaches the plug before its key does. Clean up even if the adapter
	// disconnects before reading its acknowledgement.
	let connected = {
		let writer = session.writer.clone();
		let first = locked(&writer);
		locked(shared).insert(key.clone(), session);
		write_line(&first, &wire::connected(&key))
	};
	let served = connected.and_then(|()| session_lines(&mut reader, shared, &key, &environment));
	// A session that ends with its turn open abandoned that turn, at the
	// bot's deadline or with the bot itself, so the agent is told to stop.
	let left = locked(shared).remove(&key);
	if let Some(id) = left.and_then(|session| session.open) {
		say(&wire::shown(STOP, &id, json!({})));
	}
	served.map_err(socket_error)
}

/// Pass on what the plug shows the agent, hand each reply to the command
/// that waits for it, and keep the session's open turn.
fn session_lines(reader: &mut impl BufRead, shared: &Shared, key: &str, environment: &Value) -> std::io::Result<()> {
	let opened = |open: Option<String>| {
		if let Some(session) = locked(shared).get_mut(key) {
			session.open = open;
		}
	};
	loop {
		let mut line = match frame(reader, MAX_LINE_BYTES) {
			Ok(Some(line)) => line,
			Ok(None) => return Ok(()),
			// An adapter that was killed with lines unread ends as one that left.
			Err(error) if error.kind() == ErrorKind::ConnectionReset => return Ok(()),
			Err(error) => return Err(error),
		};
		if let Some(shown) = wire::show_of(&mut line) {
			let prompt = shown["kind"] == PROMPT;
			if prompt {
				shown["env"] = environment.clone();
			}
			opened(shown["id"].as_str().filter(|_| prompt).map(str::to_owned));
			say(shown);
		} else if let Some(reply) = Reply::of(&line) {
			let waiting = locked(shared).get_mut(key).and_then(|session| {
				if reply.ended {
					session.open = None;
				}
				session.waiting.remove(&reply.request)
			});
			if let Some(waiting) = waiting {
				// best-effort: a command that stopped waiting reads no result.
				let _ = waiting.send(reply.outcome);
			}
		}
	}
}

/// How much one session's result for a command needs the sender's
/// attention. A result that never came outranks every other, because that
/// session may have taken the command.
fn weight(heard: Option<&Outcome>) -> u8 {
	match heard {
		Some(Outcome::Over) => 0,
		Some(Outcome::Taken) => 1,
		Some(Outcome::Invalid(_) | Outcome::Busy) => 2,
		None => 3,
	}
}

/// Hand one command to the session its turn names, or to every session
/// with an open turn when it names none, and wait for each plug's result.
/// Several sessions are written to at once and share one wait. The answer
/// is the result that most needs attention, and none when a session it
/// was written to gave none.
fn requested(shared: &Shared, command: &Command) -> Option<Outcome> {
	let keys = match command.turn() {
		None => {
			let sessions = locked(shared);
			let open = sessions.iter().filter(|(_, session)| session.open.is_some());
			open.map(|(key, _)| key.clone()).collect()
		}
		Some(id) => match turn_of(id) {
			Some((key, _)) => vec![key.to_owned()],
			None => return Some(Outcome::Invalid(NO_ID.into())),
		},
	};
	let until = Instant::now() + RESULT_WAIT;
	let sent: Vec<_> = match &keys[..] {
		[key] => vec![sent(shared, key, command)],
		keys => std::thread::scope(|scope| {
			let writes: Vec<_> = keys
				.iter()
				.map(|key| std::thread::Builder::new().spawn_scoped(scope, || sent(shared, key, command)))
				.collect();
			writes
				.into_iter()
				// A write that could not start or finish leaves its result unknown.
				.map(|write| write.ok().and_then(|write| write.join().ok()).unwrap_or(Sent::Unheard))
				.collect()
		}),
	};
	let mut answer = Some(Outcome::Over);
	for (sent, key) in sent.into_iter().zip(&keys) {
		let heard = match sent {
			Sent::NoSession => continue,
			Sent::Unheard => None,
			Sent::Awaited(number, result) => {
				let heard = result
					.recv_timeout(until.saturating_duration_since(Instant::now()))
					.ok();
				if heard.is_none()
					&& let Some(session) = locked(shared).get_mut(key)
				{
					session.waiting.remove(&number);
				}
				heard
			}
		};
		if weight(heard.as_ref()) > weight(answer.as_ref()) {
			answer = heard;
		}
	}
	answer
}

/// What became of the write of one request to one session.
enum Sent {
	/// The session is gone, so the request had no effect there.
	NoSession,
	/// Its number in the session, and where its result arrives.
	Awaited(u64, mpsc::Receiver<Outcome>),
	/// It may have been written, and no result will come.
	Unheard,
}

/// Write one command to the session `key` names, numbered for that session.
fn sent(shared: &Shared, key: &str, command: &Command) -> Sent {
	let (result, arrives) = mpsc::channel();
	let (number, writer) = {
		let mut routes = locked(shared);
		let Some(session) = routes.get_mut(key) else {
			return Sent::NoSession;
		};
		session.requests += 1;
		session.waiting.insert(session.requests, result);
		(session.requests, session.writer.clone())
	};
	let writer = locked(&writer);
	if write_line(&writer, &command.numbered(number)).is_err() {
		// best-effort: prevent a partial frame from joining a later command.
		let _ = writer.shutdown(std::net::Shutdown::Both);
		if let Some(session) = locked(shared).get_mut(key) {
			session.waiting.remove(&number);
		}
		return Sent::Unheard;
	}
	Sent::Awaited(number, arrives)
}

/// Only the bot's turn variables cross the socket.
pub(super) fn hello() -> String {
	let environment: Map<String, Value> = TURN_ENVIRONMENT
		.iter()
		.filter_map(|name| Some(((*name).to_owned(), json!(std::env::var(name).ok()?))))
		.collect();
	crate::bot::harness::lines::line(&wire::hello(environment))
}

#[cfg(test)]
mod tests {
	use super::*;

	#[test]
	fn a_result_belongs_to_its_connection_even_when_request_numbers_repeat() {
		let routes = Shared::default();
		let (reply, received) = mpsc::channel();
		let (writer, _reader) = UnixStream::pair().unwrap();
		let mut first = Session::new(writer);
		first.waiting.insert(1, reply);
		locked(&routes).insert("first".into(), first);
		let deliver = |key: &str, taken: bool| {
			let bytes = format!("{}\n", json!({"result":{"request":1,"taken":taken}}));
			session_lines(&mut bytes.as_bytes(), &routes, key, &Value::Null).unwrap();
		};
		deliver("second", false);
		deliver("first", true);
		assert_eq!(received.try_recv(), Ok(Outcome::Taken));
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
		write_line(&session, &wire::hello(Map::new())).unwrap();
		let key = wire::connected_of(&line()).unwrap().to_owned();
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
			&json!({"result": {"request": request["request"], "taken": true}}),
		)
		.unwrap();
		let answer = frame(&mut BufReader::new(&command), MAX_REQUEST_BYTES)
			.unwrap()
			.unwrap();
		assert_eq!(Outcome::of(&answer), Some(Outcome::Taken));
		command_served.join().unwrap();
		session.shutdown(std::net::Shutdown::Both).unwrap();
		session_served.join().unwrap();
		assert!(locked(&shared).is_empty());
	}

	#[test]
	fn a_command_for_no_turn_or_an_unknown_session_has_no_effect() {
		let shared = Shared::default();
		let thought = |id: &str| Command::Thought {
			id: id.into(),
			text: "x".into(),
		};
		assert_eq!(
			requested(&shared, &thought("gone.one")),
			Some(Outcome::Invalid(NO_ID.into()))
		);
		assert_eq!(requested(&shared, &thought("gone.1")), Some(Outcome::Over));
		assert!(locked(&shared).is_empty());
	}

	fn fail(text: &str) -> Command {
		Command::Fail {
			text: text.into(),
			unbegun: false,
		}
	}

	/// A session with an open turn that answers the request it reads with
	/// `outcome`, or leaves without answering when there is none.
	fn session(shared: &Shared, key: &str, outcome: Option<Outcome>) -> std::thread::JoinHandle<Value> {
		let (ours, theirs) = UnixStream::pair().unwrap();
		let mut session = Session::new(ours);
		session.open = Some(format!("{key}.1"));
		locked(shared).insert(key.into(), session);
		let (shared, key) = (shared.clone(), key.to_owned());
		std::thread::spawn(move || {
			let request = frame(&mut BufReader::new(&theirs), MAX_REQUEST_BYTES).unwrap().unwrap();
			let Some(outcome) = outcome else {
				locked(&shared).remove(&key);
				return request;
			};
			let bytes = format!("{}\n", Reply::to(&request, &outcome, false));
			session_lines(&mut bytes.as_bytes(), &shared, &key, &Value::Null).unwrap();
			request
		})
	}

	#[test]
	fn a_session_keeps_open_only_a_turn_the_plug_has_not_ended() {
		let shared = Shared::default();
		let (writer, _reader) = UnixStream::pair().unwrap();
		locked(&shared).insert("k".into(), Session::new(writer));
		let left = |lines: &[Value]| {
			let bytes: String = lines.iter().map(|line| format!("{line}\n")).collect();
			session_lines(&mut bytes.as_bytes(), &shared, "k", &json!({})).unwrap();
			locked(&shared).get_mut("k").unwrap().open.take()
		};
		let prompt = wire::show(wire::shown(PROMPT, "k.1", json!({"text": "go"})));
		let answered = Reply::to(&json!({"request": 1}), &Outcome::Taken, true);
		let stepped = Reply::to(&json!({"request": 1}), &Outcome::Taken, false);
		let stopped = wire::show(wire::shown(STOP, "k.1", json!({})));
		assert_eq!(left(&[]), None);
		assert_eq!(left(std::slice::from_ref(&prompt)), Some("k.1".to_owned()));
		assert_eq!(left(&[prompt.clone(), stepped]), Some("k.1".to_owned()));
		assert_eq!(left(&[prompt.clone(), answered]), None);
		assert_eq!(left(&[prompt, stopped]), None);
	}

	#[test]
	fn a_command_that_names_no_turn_reaches_every_session_with_an_open_turn() {
		let shared = Shared::default();
		assert_eq!(requested(&shared, &fail("")), Some(Outcome::Over));
		// A session with no open turn is never written to, so one that
		// would give no result costs the command nothing.
		let (idle, _unread) = UnixStream::pair().unwrap();
		locked(&shared).insert("idle".into(), Session::new(idle));
		assert_eq!(requested(&shared, &fail("")), Some(Outcome::Over));
		let unbegun = session(&shared, "unbegun", Some(Outcome::Over));
		let working = session(&shared, "working", Some(Outcome::Taken));
		assert_eq!(requested(&shared, &fail("why")), Some(Outcome::Taken));
		assert_eq!(unbegun.join().unwrap()["text"], "why");
		assert_eq!(working.join().unwrap()["verb"], "fail");
		assert_eq!(locked(&shared)["idle"].requests, 0);
	}

	#[test]
	fn a_session_that_gives_no_result_makes_the_answer_unknown_even_if_another_took_it() {
		let shared = Shared::default();
		let working = session(&shared, "working", Some(Outcome::Taken));
		let left = session(&shared, "left", None);
		assert_eq!(requested(&shared, &fail("")), None);
		working.join().unwrap();
		left.join().unwrap();
	}
}
