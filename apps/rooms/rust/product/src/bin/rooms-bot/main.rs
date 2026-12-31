//! The Rooms bot: a long-running process between a Rooms session and a coding
//! harness. It reads the session's events, runs the harness for each message
//! that addresses the bot, and posts the harness's final message as the reply.
//! Zig owns argv and help. This private binary receives the parsed request.
mod act;
mod actions;
mod adapter;
mod background;
mod checkpoints;
mod classify;
mod config;
mod context;
mod conversations;
mod direct_context;
mod engine;
mod error;
mod fault;
mod gate;
mod group;
mod harness;
mod harness_sessions;
mod home;
mod identity;
mod inbox;
mod install;
mod ledger;
mod link;
mod mcp;
mod nonce;
mod opens;
mod prompt;
mod record;
mod reminders;
mod reply;
mod request;
mod rooms;
mod runner;
mod serve;
mod stamp;
mod status;
mod store;
mod table;
mod thread_words;
mod words;

pub use error::{Declined, Error};
use request::Request;
use rooms_application::failure::Retry;
use serde_json::Value;

/// The machine-readable line a failed command prints on stdout, in the
/// `{"ok":false,"error":{class,retry,message}}` shape `session access`
/// prints, with the same class names for the same causes.
pub fn failure_line(error: &Error) -> Value {
	if let Error::Action { response, .. } = error {
		return response.clone();
	}
	let class = match error {
		Error::Declined(declined) => declined.class(),
		Error::Usage(_) => "invalid",
		Error::Config(_) => "config",
		Error::Access { .. } | Error::Asked(_) => "access",
		Error::NotReady(_) => "not-ready",
		Error::Lease(_) => "in-use",
		Error::Storage(_)
		| Error::Unsettled(_)
		| Error::State { .. }
		| Error::Unreadable { .. }
		| Error::TooLarge { .. } => "storage",
		Error::Io { .. } => "io",
		Error::Rooms(_) | Error::Unlisted(_) => "rooms",
		Error::Action { .. } => "action",
		Error::Entropy(_) => "entropy",
		Error::AgentEnded(_) => "agent",
	};
	let retry = match error {
		Error::Declined(declined) => declined.retry(),
		Error::Usage(_) | Error::Config(_) | Error::Access { .. } => Retry::AfterRequestChange,
		_ if error.is_transient() => Retry::Soon,
		_ => Retry::AfterStateChange,
	};
	rooms_services::session::control::Failure::new(class, retry, error).response()
}

/// What starts the line a failed command writes last on standard error,
/// before the error's own words.
pub const ERROR_LINE_PREFIX: &str = "rooms bot: ";

pub struct Exit {
	pub error: Error,
	pub status: i32,
}

impl From<Error> for Exit {
	fn from(error: Error) -> Self {
		Self { error, status: 1 }
	}
}

/// Run `rooms-bot control <json>`, the bot's ACP adapter as
/// `rooms-bot adapter <plug> [options]`.
pub async fn run(args: Vec<String>) -> Result<(), Exit> {
	let body = match args.as_slice() {
		[verb] if verb == "mcp" => return mcp::serve().await.map_err(Exit::from),
		[verb, body] if verb == "control" => body,
		[verb, rest @ ..] if verb == "adapter" => return adapter::run(rest).await.map_err(Exit::from),
		// A process test fills the stand-in's receipt window as another access
		// would, through the window's own reservation.
		#[cfg(feature = "test-support")]
		[verb, directory, count] if verb == "crowd" => {
			let count = count.parse().map_err(|_| Error::Usage("crowd takes a count".into()))?;
			return rooms::files::Files::open(std::path::Path::new(directory))
				.crowd(count)
				.map_err(Error::Rooms)
				.map_err(Exit::from);
		}
		_ => return Err(Error::Usage("use glowcap apps rooms bot for Rooms bot commands".into()).into()),
	};
	let request = Request::parse(body)?;
	if request.verb == "serve" {
		let mode = serve::Mode::read(&request)?;
		return serve::run(&request, mode)
			.await
			.map_err(|error| mode.failure(&request.state, error));
	}
	control(&request).await.map_err(Exit::from)
}

async fn control(request: &Request) -> Result<(), Error> {
	match request.verb.as_str() {
		"status" => {
			request.only(&[])?;
			println!("{}", status::report(&request.state, true)?);
			Ok(())
		}
		"ready" => {
			request.only(&[])?;
			status::ready(&status::report(&request.state, false)?)
		}
		"attend" => adapter::external::attend::attend(request),
		"install" | "uninstall" => {
			println!("{}", install::run(request)?);
			Ok(())
		}
		other => match (adapter::external::Verb::named(other), act::Verb::named(other)) {
			(Some(verb), _) => adapter::external::command::send(verb, request),
			(None, Some(verb)) => act::run(verb, request).await,
			(None, None) => Err(Error::Usage(format!("unknown bot command {other:?}"))),
		},
	}
}

#[tokio::main(flavor = "current_thread")]
async fn main() {
	let args = std::env::args_os()
		.skip(1)
		.map(|arg| arg.into_string())
		.collect::<Result<Vec<_>, _>>();
	let protocol = args
		.as_deref()
		.is_ok_and(|args| matches!(args.first().map(String::as_str), Some("adapter" | "mcp")));
	let result = match args {
		// glowcap's Runtime spawns local tasks, so the bot runs inside a LocalSet.
		Ok(args) => tokio::task::LocalSet::new().run_until(run(args)).await,
		Err(_) => Err(Error::Usage("bot options must be Unicode".into()).into()),
	};
	if let Err(exit) = result {
		// Protocol servers reserve stdout for framed messages.
		if !protocol {
			println!("{}", failure_line(&exit.error));
		}
		eprintln!("{}{}", ERROR_LINE_PREFIX, exit.error);
		std::process::exit(exit.status);
	}
}
