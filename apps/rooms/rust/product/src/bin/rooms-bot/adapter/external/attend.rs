//! One socket per bot. Adapters keep a connection for the life of a session.
//! Each command uses a short connection and waits for the plug's result. A
//! command that names a turn goes to that turn's session, and one that names
//! none goes to every session. Only the plug decides whether a turn is open.
//!
//! Whoever can reach the socket can prompt the agent and answer as the bot.
//! Its directory is the owner's alone, and that is the whole of who may.

use super::{
	SOCKET, directory_of,
	wire::{
		Command, Connected, Environment, Line, MAX_REQUEST_BYTES, NO_COMMAND, NO_ID, Numbered, Outcome, RESULT_WAIT,
		Shown, frame, turn_of, write_line,
	},
};
use crate::bot::{act::TURN_ENVIRONMENT, error::Error, nonce, request::Request, runner::MAX_LINE_BYTES, store};
use nix::{
	errno::Errno,
	poll::{PollFd, PollFlags, PollTimeout, poll},
};
use serde::Serialize;
use serde_json::json;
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

/// Print one line for the agent.
fn say(line: &impl Serialize) {
	let mut out = std::io::stdout().lock();
	let said = serde_json::to_writer(&mut out, line)
		.map_err(std::io::Error::from)
		.and_then(|()| writeln!(out))
		.and_then(|()| out.flush());
	if let Err(error) = said {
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
	let directory = directory_of(&store::directory(&request.state)?);
	let socket = directory.join(SOCKET);
	let lock = private_directory(&directory).map_err(Error::io("keeping the external agent's directory private"))?;
	let _guard = match rooms_platform::storage::LocalLock::try_acquire(lock) {
		Ok(guard) => guard,
		Err(TryLockError::WouldBlock) => {
			return Err(Error::Usage(
				"another bot attend already holds this bot directory, and one agent answers for a bot. Stop it before you \
				 start this one"
					.into(),
			));
		}
		Err(TryLockError::Error(error)) => return Err(Error::io("locking the bot attend lock")(error)),
	};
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
				.and_then(|()| write_line(&stream, &Some(Outcome::Busy)));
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
	// A command's answer is the outcome, or none when no session said.
	let answer = |heard: Option<Outcome>| write_line(stream, &heard).map_err(socket_error);
	let mut environment = match frame(&mut reader, MAX_REQUEST_BYTES) {
		Ok(Some(Line::Hello(environment))) => environment,
		Ok(Some(Line::Command(command))) => return answer(requested(shared, &command)),
		Ok(None) => return Ok(()),
		Ok(Some(Line::Show(_) | Line::Reply(_))) => return answer(Some(Outcome::Invalid(NO_COMMAND.into()))),
		Err(error) if error.kind() == ErrorKind::InvalidData => {
			return answer(Some(Outcome::Invalid(NO_COMMAND.into())));
		}
		Err(error) => return Err(socket_error(error)),
	};
	// The agent runs its commands with these, so no other name reaches it.
	environment.retain(|name, _| TURN_ENVIRONMENT.contains(&name.as_str()));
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
		write_line(&first, &Connected { key: key.clone() })
	};
	let served = connected.and_then(|()| session_lines(&mut reader, shared, &key, &environment));
	// A session that ends with its turn open abandoned that turn, at the
	// bot's deadline or with the bot itself, so the agent is told to stop.
	let left = locked(shared).remove(&key);
	if let Some(id) = left.and_then(|session| session.open) {
		say(&Shown::Stop { id });
	}
	served.map_err(socket_error)
}

/// Pass on what the plug shows the agent, hand each reply to the command
/// that waits for it, and keep the session's open turn.
fn session_lines(
	reader: &mut impl BufRead,
	shared: &Shared,
	key: &str,
	environment: &Environment,
) -> std::io::Result<()> {
	let opened = |open: Option<String>| {
		if let Some(session) = locked(shared).get_mut(key) {
			session.open = open;
		}
	};
	loop {
		let line = match frame(reader, MAX_LINE_BYTES) {
			Ok(Some(line)) => line,
			Ok(None) => return Ok(()),
			// An adapter that was killed with lines unread ends as one that left.
			Err(error) if error.kind() == ErrorKind::ConnectionReset => return Ok(()),
			Err(error) => return Err(error),
		};
		match line {
			Line::Show(mut shown) => {
				opened(match &mut shown {
					Shown::Prompt { id, env, .. } => {
						env.clone_from(environment);
						Some(id.clone())
					}
					Shown::Stop { .. } => None,
				});
				say(&shown);
			}
			Line::Reply(reply) => {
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
			// A session greets once, and sends no command.
			Line::Hello(_) | Line::Command(_) => {}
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
/// with an open turn when it names none, and wait for each plug's result
/// under one deadline. The answer is the result that most needs
/// attention, and none when a session it was written to gave none.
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
	let sent: Vec<_> = keys.iter().map(|key| sent(shared, key, command)).collect();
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
	let numbered = Numbered {
		request: number,
		command,
	};
	if write_line(&writer, &numbered).is_err() {
		// best-effort: prevent a partial frame from joining a later command.
		let _ = writer.shutdown(std::net::Shutdown::Both);
		if let Some(session) = locked(shared).get_mut(key) {
			session.waiting.remove(&number);
		}
		return Sent::Unheard;
	}
	Sent::Awaited(number, arrives)
}

#[cfg(test)]
mod tests;
