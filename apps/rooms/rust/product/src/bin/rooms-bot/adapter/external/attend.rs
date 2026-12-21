//! How an external agent and its bot reach each other. `bot attend` is the
//! agent's side: it holds the bot's socket and writes one JSON line for each
//! prompt and each stop the plug shows. `rooms-bot external <socket>` is
//! the relay the plug starts for a session: it carries the plug's lines to
//! that socket and the agent's steps and answers back. `bot step` and
//! `bot answer` each make one request at the socket and wait for what the
//! plug did with it.
//!
//! The plug decides everything. The socket's holder routes a request to the
//! relay whose key starts the turn's id, and gives the command the plug's
//! own result unread. A relay that cannot reach the socket, or loses it,
//! exits with the reason, which fails the session as a harness's exit does.
//!
//! Whoever can reach the socket can prompt the agent and answer as the bot.
//! Its directory is the owner's alone, and that is the whole of who may.

use super::{INVALID, MAX_TEXT_BYTES, OVER, TAKEN, socket_of};
use crate::bot::{
	act::TURN_ENVIRONMENT,
	error::{Declined, Error},
	request::Request,
	store,
};
use serde_json::{Map, Value, json};
use std::{
	collections::BTreeMap,
	fs::TryLockError,
	io::{BufRead, BufReader, Read, Write},
	os::unix::{
		fs::{DirBuilderExt, PermissionsExt},
		net::{UnixListener, UnixStream},
	},
	path::Path,
	sync::{Arc, Mutex, MutexGuard, PoisonError, mpsc},
	time::Duration,
};

/// How long a step or an answer waits for the plug's result.
const RESULT_WAIT: Duration = Duration::from_secs(10);
/// What the relay says when nothing holds the socket.
const NOBODY_ATTENDS: &str = "no agent attends this bot. Run glowcap apps rooms bot attend --dir <bot directory> in the agent that answers for it, then send the message again";
/// What the relay says when the socket's holder goes away.
const STOPPED_ATTENDING: &str = "the agent stopped attending this bot";
/// The file `bot attend` locks while it runs, beside the socket, so one
/// agent answers for a bot.
const LOCK: &str = "attend.lock";
/// The longest request the socket's holder reads: a full step or answer
/// with every byte of its text escaped, and its other members.
const MAX_REQUEST_BYTES: usize = 6 * MAX_TEXT_BYTES + 4096;
/// Why a request that names no turn is refused.
const NO_ID: &str = "--id names no turn. Use the id the prompt named";

/// A request waiting for the plug's result: the relay it went to, and where
/// the result goes.
type Waiting = (String, mpsc::Sender<Value>);

/// What the socket's holder keeps: each relay by its key, and each request
/// the plug has not answered. A relay's connection has its own lock, so a
/// slow relay holds up only the requests for its own turns.
#[derive(Default)]
struct Routes {
	relays: BTreeMap<String, Arc<Mutex<UnixStream>>>,
	waiting: BTreeMap<u64, Waiting>,
	requests: u64,
}

type Shared = Arc<Mutex<Routes>>;

fn locked<T>(lock: &Mutex<T>) -> MutexGuard<'_, T> {
	lock.lock().unwrap_or_else(PoisonError::into_inner)
}

fn write_line(mut to: &UnixStream, value: &Value) -> std::io::Result<()> {
	to.write_all(format!("{value}\n").as_bytes())
}

/// One line the attending agent reads on standard output. When nothing
/// reads it, attending is over: the process ends, which closes the socket,
/// and each relay then ends its session with the reason.
fn say(value: &Value) {
	let mut out = std::io::stdout().lock();
	if writeln!(out, "{value}").and_then(|()| out.flush()).is_err() {
		// best-effort: with no reader left, the exit status is what remains.
		let _ = writeln!(std::io::stderr(), "bot attend: nothing reads its output, so it stopped");
		std::process::exit(1);
	}
}

/// Attend the bot in `request.state` until stopped: hold its socket, and
/// write each prompt and stop for the agent.
pub fn attend(request: &Request) -> Result<(), Error> {
	request.only(&[])?;
	let socket = socket_of(&store::directory(&request.state)?);
	let directory = socket.parent().unwrap_or(Path::new("."));
	std::fs::DirBuilder::new()
		.recursive(true)
		.mode(0o700)
		.create(directory)
		.and_then(|()| std::fs::set_permissions(directory, std::fs::Permissions::from_mode(0o700)))
		.map_err(Error::io("keeping the external agent's directory private"))?;
	let lock = std::fs::File::options()
		.create(true)
		.truncate(false)
		.write(true)
		.open(directory.join(LOCK))
		.map_err(Error::io("opening the bot attend lock"))?;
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
	match std::fs::remove_file(&socket) {
		Err(error) if error.kind() != std::io::ErrorKind::NotFound => {
			return Err(Error::io("removing the socket an earlier bot attend left")(error));
		}
		_ => {}
	}
	let listener = UnixListener::bind(&socket).map_err(Error::io("holding the bot's agent socket"))?;
	say(&json!({"kind": "attending"}));
	let shared = Shared::default();
	for stream in listener.incoming() {
		let stream = stream.map_err(Error::io("accepting at the bot's agent socket"))?;
		let shared = shared.clone();
		std::thread::Builder::new()
			.spawn(move || {
				if let Err(error) = serve(&stream, &shared) {
					// The agent reads this stream, so a failure it can act on goes there.
					say(&json!({"kind": "error", "error": error.to_string()}));
				}
			})
			.map_err(Error::io("starting a reader for the bot's agent socket"))?;
	}
	Ok(())
}

/// Serve one connection: a relay, from its hello on, or one request.
fn serve(stream: &UnixStream, shared: &Shared) -> Result<(), Error> {
	let mut reader = BufReader::new(stream);
	let mut first = String::new();
	let read = (&mut reader)
		.take(MAX_REQUEST_BYTES as u64 + 1)
		.read_line(&mut first)
		.map_err(Error::io("reading the bot's agent socket"))?;
	if read == 0 {
		return Ok(());
	}
	let answer = |result: &Value| write_line(stream, result).map_err(Error::io("answering a bot command"));
	if read > MAX_REQUEST_BYTES {
		return answer(&json!({INVALID: "the request is longer than a step or an answer"}));
	}
	let first: Value = serde_json::from_str(&first).unwrap_or_default();
	let Some(key) = first.pointer("/hello/key").and_then(Value::as_str) else {
		return answer(&requested(shared, first));
	};
	let environment = first.pointer("/hello/env").cloned().unwrap_or_default();
	let writer = stream.try_clone().map_err(Error::io("keeping a relay's connection"))?;
	locked(shared)
		.relays
		.insert(key.to_owned(), Arc::new(Mutex::new(writer)));
	let served = relay_lines(reader.lines(), shared, &environment);
	let mut routes = locked(shared);
	routes.relays.remove(key);
	// Dropping a sender tells its command no result is coming.
	routes.waiting.retain(|_, (relay, _)| relay != key);
	served
}

/// Read a relay's lines: what the plug shows goes to the agent, and a
/// result goes to the command that waits for it.
fn relay_lines(
	lines: std::io::Lines<BufReader<&UnixStream>>,
	shared: &Shared,
	environment: &Value,
) -> Result<(), Error> {
	for line in lines {
		let line = line.map_err(Error::io("reading a relay"))?;
		let Ok(mut line) = serde_json::from_str::<Value>(&line) else {
			continue;
		};
		if let Some(shown) = line.get_mut("show") {
			if shown["kind"] == "prompt" {
				shown["env"] = environment.clone();
			}
			say(shown);
		} else if let Some(result) = line.get_mut("result") {
			let waiting = result["request"]
				.as_u64()
				.and_then(|request| locked(shared).waiting.remove(&request));
			if let Some((_, waiting)) = waiting {
				// best-effort: a command that stopped waiting reads no result.
				let _ = waiting.send(result.take());
			}
		}
	}
	Ok(())
}

/// Hand one request to the relay its turn names and wait for the plug's
/// result. With no result, the answer names no outcome, and the command
/// reads that as unknown.
fn requested(shared: &Shared, mut request: Value) -> Value {
	let id = request["id"].as_str().and_then(|id| id.split_once('.'));
	let Some((key, _)) = id else {
		return json!({INVALID: NO_ID});
	};
	let key = key.to_owned();
	let (result, sent) = mpsc::channel();
	let (number, relay) = {
		let mut routes = locked(shared);
		let Some(relay) = routes.relays.get(&key).cloned() else {
			return json!({OVER: true});
		};
		routes.requests += 1;
		let number = routes.requests;
		routes.waiting.insert(number, (key, result));
		(number, relay)
	};
	request["request"] = json!(number);
	// The plug acts on whole lines only, so a write that failed sent nothing.
	if write_line(&locked(&relay), &request).is_err() {
		locked(shared).waiting.remove(&number);
		return json!({OVER: true});
	}
	sent.recv_timeout(RESULT_WAIT).unwrap_or_else(|_| {
		locked(shared).waiting.remove(&number);
		json!({})
	})
}

/// `bot step` or `bot answer`: send it for the turn `--id` names and
/// report what the plug did.
pub fn send(request: &Request) -> Result<(), Error> {
	request.only(&["id", "title", "text", "failed"])?;
	let id = request
		.single("id")?
		.ok_or_else(|| Error::Usage(format!("{} needs --id, the id the prompt named", request.verb)))?;
	let text = match request.single("text")? {
		Some("-") => {
			// One byte past what the plug takes, so it refuses a longer text.
			let mut text = String::new();
			std::io::stdin()
				.lock()
				.take(MAX_TEXT_BYTES as u64 + 1)
				.read_to_string(&mut text)
				.map_err(Error::io("reading the text from standard input"))?;
			text
		}
		Some(text) => text.to_owned(),
		None => String::new(),
	};
	let mut line = json!({"verb": request.verb, "id": id, "text": text});
	if let Some(title) = request.single("title")? {
		line["title"] = json!(title);
	}
	if request.named.contains_key("failed") {
		line["failed"] = json!(true);
	}
	let socket = socket_of(&store::directory(&request.state)?);
	let stream = UnixStream::connect(&socket).map_err(|_| {
		Error::NotReady(
			"no bot attend holds this bot directory, so no turn is under way. Start bot attend first".into(),
		)
	})?;
	let reach = || Error::io("reaching the bot's agent socket");
	write_line(&stream, &line).map_err(reach())?;
	let mut answer = String::new();
	BufReader::new(&stream).read_line(&mut answer).map_err(reach())?;
	let answer: Value = serde_json::from_str(&answer).unwrap_or_default();
	if answer[TAKEN] == json!(true) {
		Ok(())
	} else if answer[OVER] == json!(true) {
		Err(Error::Declined(Declined::NoTurn))
	} else if let Some(why) = answer[INVALID].as_str() {
		Err(Error::Usage(why.to_owned()))
	} else {
		// The plug's result never came, so it may have taken this.
		Err(Error::Declined(Declined::Changed))
	}
}

/// Run the relay for one session until the plug closes its input, and exit
/// with the reason when the socket cannot be reached or goes away.
pub fn relay(socket: &Path) -> Result<(), Error> {
	let stream = UnixStream::connect(socket).map_err(|_| Error::AgentEnded(NOBODY_ATTENDS.into()))?;
	let mut key = [0; 16];
	rooms_platform::entropy::fill(&mut key).map_err(|error| Error::Entropy(error.to_string()))?;
	let key = format!("{:032x}", u128::from_be_bytes(key));
	let environment: Map<String, Value> = TURN_ENVIRONMENT
		.iter()
		.filter_map(|name| Some(((*name).to_owned(), json!(std::env::var(name).ok()?))))
		.collect();
	let lost = |_| Error::AgentEnded(STOPPED_ATTENDING.into());
	write_line(&stream, &json!({"hello": {"key": key, "env": environment}})).map_err(lost)?;
	println!("{}", json!({"connected": key}));
	let from_agent = stream
		.try_clone()
		.map_err(Error::io("keeping the relay's connection"))?;
	std::thread::Builder::new()
		.spawn(move || {
			let mut out = std::io::stdout();
			for line in BufReader::new(&from_agent).lines().map_while(Result::ok) {
				if writeln!(out, "{line}").and_then(|()| out.flush()).is_err() {
					return;
				}
			}
			// The plug reads the last line of standard error as why the relay ended.
			eprintln!("{STOPPED_ATTENDING}");
			std::process::exit(1);
		})
		.map_err(Error::io("starting the relay's reader"))?;
	for line in std::io::stdin().lock().lines() {
		let line = line.map_err(Error::io("reading the plug"))?;
		(&stream).write_all(format!("{line}\n").as_bytes()).map_err(lost)?;
	}
	Ok(())
}
