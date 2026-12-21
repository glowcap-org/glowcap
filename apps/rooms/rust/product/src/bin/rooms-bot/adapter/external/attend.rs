//! How an external agent and its bot reach each other. `bot attend` is the
//! agent's side: it holds the bot's socket and writes one JSON line for each
//! prompt and each stop the plug shows. `rooms-bot external <socket>` is
//! the relay the plug starts for a session: it carries the plug's lines to
//! that socket and the agent's steps and answers back. `bot step` and
//! `bot answer` each make one request at the socket and wait for what the
//! plug did with it.
//!
//! The plug decides everything. The socket's holder routes a request to the
//! relay whose key starts the turn's handle, and gives the command the
//! plug's own result. A relay that cannot reach the socket, or loses it,
//! exits with the reason, which fails the session as a harness's exit does.

use super::{MAX_TEXT_BYTES, TURN_OVER, socket_of};
use crate::bot::{act::TURN_ENVIRONMENT, error::Error, request::Request, store};
use serde_json::{Map, Value, json};
use std::{
	collections::BTreeMap,
	io::{BufRead, BufReader, Read, Write},
	os::unix::{
		fs::PermissionsExt,
		net::{UnixListener, UnixStream},
	},
	path::Path,
	sync::{Arc, Mutex, PoisonError, mpsc},
	time::Duration,
};

/// How long a step or an answer waits for the plug's result.
const RESULT_WAIT: Duration = Duration::from_secs(10);
/// What the relay says when nothing holds the socket.
const NOBODY_ATTENDS: &str = "no agent attends this bot. Run glowcap apps rooms bot attend --dir <bot directory> in the agent that answers for it, then send the message again";
/// What the relay says when the socket's holder goes away.
const STOPPED_ATTENDING: &str = "the agent stopped attending this bot";

/// A request waiting for the plug's result: the relay it went to, and where
/// the result goes.
type Waiting = (String, mpsc::Sender<Option<String>>);

/// What the socket's holder keeps: each relay by its key, and each request
/// the plug has not answered.
#[derive(Default)]
struct Routes {
	relays: BTreeMap<String, UnixStream>,
	waiting: BTreeMap<u64, Waiting>,
	requests: u64,
}

type Shared = Arc<Mutex<Routes>>;

fn routes(shared: &Shared) -> std::sync::MutexGuard<'_, Routes> {
	shared.lock().unwrap_or_else(PoisonError::into_inner)
}

fn write_line(mut to: &UnixStream, value: &Value) -> std::io::Result<()> {
	to.write_all(format!("{value}\n").as_bytes())
}

/// One line the attending agent reads on standard output.
fn say(value: &Value) -> Result<(), Error> {
	let mut out = std::io::stdout().lock();
	writeln!(out, "{value}")
		.and_then(|()| out.flush())
		.map_err(Error::io("writing a line to the attending agent"))
}

/// Attend the bot in `request.state` until stopped: hold its socket, and
/// write each prompt and stop for the agent.
pub fn attend(request: &Request) -> Result<(), Error> {
	request.only(&[])?;
	let socket = socket_of(&store::directory(&request.state)?);
	if UnixStream::connect(&socket).is_ok() {
		return Err(Error::Usage(
			"another bot attend already holds this bot directory. One agent answers for a bot".into(),
		));
	}
	if let Some(directory) = socket.parent() {
		std::fs::create_dir_all(directory).map_err(Error::io("creating the external agent's directory"))?;
	}
	match std::fs::remove_file(&socket) {
		Err(error) if error.kind() != std::io::ErrorKind::NotFound => {
			return Err(Error::io("removing the socket an earlier bot attend left")(error));
		}
		_ => {}
	}
	let listener = UnixListener::bind(&socket).map_err(Error::io("holding the bot's agent socket"))?;
	std::fs::set_permissions(&socket, std::fs::Permissions::from_mode(0o600))
		.map_err(Error::io("keeping the bot's agent socket private"))?;
	say(&json!({"kind": "attending"}))?;
	let shared = Shared::default();
	for stream in listener.incoming() {
		let stream = stream.map_err(Error::io("accepting at the bot's agent socket"))?;
		let shared = shared.clone();
		std::thread::Builder::new()
			.spawn(move || {
				if let Err(error) = serve(&stream, &shared) {
					// The agent reads this stream, so a failure it can act on goes there.
					// best-effort: a closed standard output ends attend at its next line.
					let _ = say(&json!({"kind": "error", "error": error.to_string()}));
				}
			})
			.map_err(Error::io("starting a reader for the bot's agent socket"))?;
	}
	Ok(())
}

/// Serve one connection: a relay, from its hello on, or one request.
fn serve(stream: &UnixStream, shared: &Shared) -> Result<(), Error> {
	let mut lines = BufReader::new(stream).lines();
	let read = Error::io("reading the bot's agent socket");
	let Some(first) = lines.next().transpose().map_err(read)? else {
		return Ok(());
	};
	let first: Value = serde_json::from_str(&first).unwrap_or_default();
	let Some(key) = first.pointer("/hello/key").and_then(Value::as_str) else {
		let refused = requested(shared, first);
		return write_line(stream, &json!({"error": refused})).map_err(Error::io("answering a bot command"));
	};
	let environment = first.pointer("/hello/env").cloned().unwrap_or_default();
	let writer = stream.try_clone().map_err(Error::io("keeping a relay's connection"))?;
	routes(shared).relays.insert(key.to_owned(), writer);
	let served = relay_lines(lines, shared, &environment);
	let mut routes = routes(shared);
	routes.relays.remove(key);
	// Dropping a sender tells its command the turn is over.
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
			say(shown)?;
		} else if let Some(request) = line.pointer("/result/request").and_then(Value::as_u64) {
			let refused = line.pointer("/result/error").and_then(Value::as_str).map(str::to_owned);
			if let Some((_, waiting)) = routes(shared).waiting.remove(&request) {
				// best-effort: a command that stopped waiting reads no result.
				let _ = waiting.send(refused);
			}
		}
	}
	Ok(())
}

/// Hand one request to the relay its turn names and wait for the plug's
/// result: none when the plug took it, or why it refused.
fn requested(shared: &Shared, mut request: Value) -> Option<String> {
	let key = request["turn"]
		.as_str()
		.and_then(|turn| turn.split_once('.'))?
		.0
		.to_owned();
	let (result, sent) = mpsc::channel();
	{
		let mut routes = routes(shared);
		let id = routes.requests + 1;
		request["request"] = json!(id);
		let Some(relay) = routes.relays.get(&key) else {
			return Some(TURN_OVER.into());
		};
		if write_line(relay, &request).is_err() {
			return Some(TURN_OVER.into());
		}
		routes.requests = id;
		routes.waiting.insert(id, (key, result));
	}
	match sent.recv_timeout(RESULT_WAIT) {
		Ok(refused) => refused,
		Err(mpsc::RecvTimeoutError::Disconnected) => Some(TURN_OVER.into()),
		Err(mpsc::RecvTimeoutError::Timeout) => Some("the bot did not say whether it took this in time".into()),
	}
}

/// `bot step` or `bot answer`: send it for the turn `--turn` names and
/// report what the plug did.
pub fn send(request: &Request) -> Result<(), Error> {
	request.only(&["turn", "title", "text", "failed"])?;
	let turn = request
		.single("turn")?
		.ok_or_else(|| Error::Usage(format!("{} needs --turn, the turn the prompt named", request.verb)))?;
	let text = match request.single("text")? {
		Some("-") => {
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
	if text.len() > MAX_TEXT_BYTES {
		return Err(Error::Usage(format!(
			"--text holds more than {MAX_TEXT_BYTES} bytes. Send less, or send a file with bot send"
		)));
	}
	let mut line = json!({"verb": request.verb, "turn": turn, "text": text});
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
	match answer["error"].as_str() {
		Some(refused) => Err(Error::Usage(refused.to_owned())),
		None => Ok(()),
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
