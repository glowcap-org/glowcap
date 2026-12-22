//! The agent's side of a command: `bot step`, `bot thought`, `bot answer`,
//! and `bot fail` each send one to the socket `bot attend` holds and report
//! what the plug did with it.

use super::{
	SOCKET, directory_of, no_kind, reportable,
	wire::{Command, Line, MAX_REQUEST_BYTES, MAX_TEXT_BYTES, Outcome, RESULT_WAIT, TOO_LONG, Verb, frame, write_line},
};
use crate::bot::{
	error::{Declined, Error},
	harness::FailureKind,
	request::Request,
	store,
};
use std::{
	io::{BufReader, ErrorKind, Read},
	os::unix::net::UnixStream,
	time::Duration,
};

/// How long a command waits for its answer, which is longer than the
/// listener waits for the plug's result.
const ANSWER_WAIT: Duration = RESULT_WAIT.saturating_mul(2);

/// The text `--text` names, read from standard input when it is `-`.
fn text(request: &Request) -> Result<String, Error> {
	match request.single("text")? {
		Some("-") => {
			// One byte past the limit shows a longer text without reading it all.
			let mut text = Vec::new();
			std::io::stdin()
				.lock()
				.take(MAX_TEXT_BYTES as u64 + 1)
				.read_to_end(&mut text)
				.map_err(Error::io("reading the text from standard input"))?;
			if text.len() > MAX_TEXT_BYTES {
				return Err(Error::Usage(TOO_LONG.into()));
			}
			String::from_utf8(text).map_err(|_| Error::Usage("the text on standard input is not UTF-8".into()))
		}
		Some(text) => Ok(text.to_owned()),
		None => Ok(String::new()),
	}
}

/// The kind `--kind` names, which is one an agent can report.
fn kind(request: &Request) -> Result<Option<FailureKind>, Error> {
	let Some(name) = request.single("kind")? else {
		return Ok(None);
	};
	FailureKind::parse(name)
		.filter(|kind| reportable(*kind))
		.map(Some)
		.ok_or_else(|| Error::Usage(no_kind()))
}

/// Send the agent's command and report what the plug did with it. A
/// failure succeeds when no turn is left to fail, so an agent can run it
/// whenever it stops.
pub fn send(verb: Verb, request: &Request) -> Result<(), Error> {
	request.only(verb.flags())?;
	let id = || {
		let id = request.single("id")?;
		id.map(str::to_owned)
			.ok_or_else(|| Error::Usage(format!("{} needs --id, the id the prompt named", verb.name())))
	};
	let command = match verb {
		Verb::Step => Command::Step {
			id: id()?,
			title: request.single("title")?.unwrap_or_default().to_owned(),
			text: text(request)?,
			failed: request.named.contains_key("failed"),
		},
		Verb::Thought => Command::Thought {
			id: id()?,
			text: text(request)?,
		},
		Verb::Answer => Command::Answer {
			id: id()?,
			text: text(request)?,
		},
		Verb::Fail if request.named.contains_key("id") => Command::FailPrompt {
			id: id()?,
			text: text(request)?,
			kind: kind(request)?,
		},
		Verb::Fail => Command::Fail {
			text: text(request)?,
			unbegun: request.named.contains_key("unbegun"),
			kind: kind(request)?,
		},
	};
	if command.too_long() {
		return Err(Error::Usage(TOO_LONG.into()));
	}
	let socket = directory_of(&store::directory(&request.state)?).join(SOCKET);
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
	// Once the command may have left, a lost answer does not say it had no
	// effect.
	let unheard = |_| Error::Declined(Declined::Unheard);
	stream
		.set_write_timeout(Some(RESULT_WAIT))
		.and_then(|()| stream.set_read_timeout(Some(ANSWER_WAIT)))
		.map_err(Error::io("setting the command timeout"))?;
	write_line(&stream, &Line::Command(command)).map_err(unheard)?;
	let answer: Option<Outcome> = frame(&mut BufReader::new(stream), MAX_REQUEST_BYTES)
		.map_err(unheard)?
		.flatten();
	match answer {
		Some(Outcome::Taken) => Ok(()),
		Some(Outcome::Over) if verb == Verb::Fail => Ok(()),
		Some(Outcome::Over) => Err(Error::Declined(Declined::NoTurn)),
		Some(Outcome::Invalid(why)) => Err(Error::Usage(why)),
		Some(Outcome::Busy) => Err(Error::Declined(Declined::Busy)),
		None => Err(Error::Declined(Declined::Unheard)),
	}
}
