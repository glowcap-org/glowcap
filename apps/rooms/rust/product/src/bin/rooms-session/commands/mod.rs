//! Private command front behind the Zig argv catalog. This composes local
//! requests and session startup. The shared application owns Rooms effects.
mod access;
mod acquisition;
mod admission;
use admission::command;
use rooms_application::failure::Retry;
mod bootstrap;

mod listen;
mod options;
mod supervise;
mod team;
mod workspace;
use options::Options;
use rooms_services::session::control::{Failure, MAX_REQUEST_BYTES};
use serde_json::{Value, json};
use std::{io::Write, path::Path, time::Duration};
use tokio::{
	io::{AsyncBufReadExt, AsyncWriteExt, BufReader},
	net::UnixStream,
};

fn emit(value: &Value) -> Result<(), Failure> {
	let mut output = std::io::stdout().lock();
	serde_json::to_writer(&mut output, value)?;
	writeln!(output)?;
	output.flush()?;
	Ok(())
}
pub(crate) fn operation() -> Result<String, Failure> {
	rooms_platform::entropy::identifier().map_err(|error| Failure::new("entropy", Retry::AfterStateChange, error))
}
async fn request(state: &Path, request: Value) -> Result<Value, Failure> {
	request_encoded(
		state,
		request["verb"].as_str().unwrap_or("control request"),
		&serde_json::to_vec(&request)?,
	)
	.await
}
async fn request_encoded(state: &Path, verb: &str, encoded: &[u8]) -> Result<Value, Failure> {
	let result = tokio::time::timeout(Duration::from_secs(40), async {
		let mut stream = UnixStream::connect(state.join("control.sock"))
			.await
			.map_err(|error| match error.kind() {
				std::io::ErrorKind::NotFound | std::io::ErrorKind::ConnectionRefused => Failure::new(
					"not-running",
					Retry::AfterStateChange,
					format!(
						"no session is running in {}. Start it with session start using the same --dir, then try again",
						state.display()
					),
				),
				_ => Failure::from(error),
			})?;
		let mut bytes = encoded.to_vec();
		bytes.push(b'\n');
		if bytes.len() > MAX_REQUEST_BYTES {
			return Err(Failure::exhausted("control request exceeds 1 MiB"));
		}
		stream.write_all(&bytes).await?;
		let mut read = BufReader::new(stream);
		let mut bytes = Vec::new();
		loop {
			let available = read.fill_buf().await.map_err(Failure::uncertain)?;
			if available.is_empty() {
				return Err(Failure::uncertain(
					"control response interrupted; inspect status before retrying",
				));
			}
			let end = available.iter().position(|b| *b == b'\n');
			let count = end.map_or(available.len(), |i| i + 1);
			if bytes.len() + count > 20 * 1024 * 1024 {
				return Err(Failure::uncertain(
					"control response exceeds 20 MiB; inspect the session before retrying",
				));
			}
			bytes.extend_from_slice(&available[..count]);
			read.consume(count);
			if end.is_some() {
				break;
			}
		}
		let reply: Value = serde_json::from_slice(&bytes).map_err(Failure::uncertain)?;
		if reply["ok"] != true {
			return Err(serde_json::from_value(reply["error"].clone()).map_err(Failure::uncertain)?);
		}
		Ok(reply)
	})
	.await;
	result
		.map_err(|_| Failure::uncertain("control deadline expired; inspect status before retrying"))?
		.map_err(|mut error: Failure| {
			error.message = format!("{verb}: {}", error.message);
			error
		})
}
async fn execute(options: &Options) -> Result<Value, Failure> {
	match options.verb.as_str() {
		"start" => supervise::start(options).await,
		"join" => workspace::join(options).await,
		"invitations" => request(&options.state, json!({"verb":"invitations","directory":options.get("directory").ok_or_else(|| Failure::invalid("--directory is required"))?,"mode":options.get("mode")})).await,
		"recover" => acquisition::recover(options).await,
		"tick" => {
			request(
				&options.state,
				json!({"verb":"tick", "wait":options.number("wait",30)?, "after_id":options.number("after-id",0)?}),
			)
			.await
		}
		"reply" => {
			let target = workspace::target(options).await?;
			let text = options
				.get("text")
				.ok_or_else(|| Failure::invalid("reply needs --text"))?;
			// `Options::read` refused an unreadable event number before this point.
			let acknowledged = options.event_ids()?.first().copied();
			let sent = command(options, "say", vec![target, text.into()]).await?;
			if let Some(id) = acknowledged
				&& let Err(error) = request(&options.state, json!({"verb":"ack", "ids":[id]})).await
			{
				return Err(Failure::uncertain(format!(
					"reply completed (operation {}), but acknowledgment failed: {error}; dismiss the event, do not resend",
					sent["operation"]
				)));
			}
			Ok(sent)
		}
		"leave" => command(options, "leaveConversation", vec![workspace::target(options).await?]).await,
		"dismiss" => {
			let ids = options.event_ids()?;
			request(&options.state, json!({"verb":"ack", "ids":ids})).await
		}
		"resume" => request(&options.state, json!({"verb":"resume"})).await,
		"command" => command(options, &options.arguments[0], options.arguments[1..].to_vec()).await,
		"stop" => {
			let result = request(&options.state, json!({"verb":"stop"})).await?;
			let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
			while options.state.join("control.sock").exists() {
				if tokio::time::Instant::now() >= deadline {
					return Err(Failure::uncertain("session is still stopping; inspect control.log"));
				}
				tokio::time::sleep(Duration::from_millis(50)).await;
			}
			Ok(result)
		}
		"status" => request(&options.state, json!({"verb":"status"})).await,
		"memory" => request(&options.state, json!({"verb":"memory","limit":options.get("limit")})).await,
		_ => Err(Failure::invalid("unknown Rooms command")),
	}
}
fn check_input(options: &Options) -> Result<(), super::Stop> {
	use crate::deployment::{MAX_TARGET, validate_target};
	use std::io::Read;

	#[derive(serde::Deserialize)]
	#[serde(deny_unknown_fields)]
	struct Query {
		target: String,
	}

	let external = options.get("external").is_some();
	let explain = options.get("explain").is_some();
	if external && explain {
		return Err("Choose either --explain or --external.".to_owned().into());
	}
	// A query nests one JSON string. Even escaping every byte as a
	// unicode escape must leave room for the envelope.
	let limit = if external { MAX_TARGET * 6 + 64 } else { MAX_TARGET };
	let mut bytes = Vec::new();
	std::io::stdin()
		.lock()
		.take((limit + 1) as u64)
		.read_to_end(&mut bytes)
		.map_err(|e| e.to_string())?;
	if bytes.len() > limit {
		return Err("Rooms target input too large".to_owned().into());
	}
	if external {
		let query: Query =
			serde_json::from_slice(&bytes).map_err(|_| "Expected an external query with a target string".to_owned())?;
		bytes = query.target.into_bytes();
	}
	let target = validate_target(&bytes).map_err(|e| {
		// A parser error can quote input. Keep it out of infrastructure logs.
		if external {
			e.shown()
				.unwrap_or("Invalid Rooms target. Run deployment validate on the JSON file for details.")
				.to_owned()
		} else {
			e.to_string()
		}
	})?;
	if explain {
		return target.explain().map_err(|e| e.to_string().into());
	}
	emit(&json!({"generation":target.generation})).map_err(|e| e.to_string().into())
}

pub async fn run(body: &str) -> Result<(), super::Stop> {
	let options = Options::read(body);
	if let Ok(opts) = &options
		&& opts.verb == "deployment-validate"
	{
		return check_input(opts);
	}
	let (root, lock) = options
		.as_ref()
		.map(|opts| (opts.state.clone(), opts.get("maintenance-lock").map(str::to_owned)))
		.unwrap_or_default();
	let mut json_output = true;
	let result = async {
		let options = options?;
		if options.verb == "configure" {
			json_output = ["json", "request", "admit"]
				.iter()
				.any(|flag| options.get(flag).is_some());
			let command = options.deployment()?;
			return crate::deployment::run(&options.state, command)
				.await
				.map_err(|cause| Failure::invalid(cause.to_string()));
		}
		if options.verb.starts_with("team-") {
			return team::run(&options).await;
		}
		if options.verb.starts_with("access-") {
			return access::run(&options).await;
		}
		if options.verb == "listen" {
			return listen::run(&options.state).await;
		}
		execute(&options).await
	}
	.await;
	match result {
		Ok(value) => {
			if json_output {
				emit(&value).map_err(|error| error.to_string())?;
			} else {
				crate::deployment::display::print(&value, &root, lock.as_deref()).map_err(|error| error.to_string())?;
			}
			if value["ok"] == true {
				return Ok(());
			}
			Err(super::Stop {
				status: 1,
				text: json_output.then(|| {
					value["summary"]
						.as_str()
						.unwrap_or("Command failed. Check the returned report.")
						.to_owned()
				}),
			})
		}
		Err(error) => {
			if json_output {
				emit(&error.response()).map_err(|e| e.to_string())?;
			}
			Err(error.to_string().into())
		}
	}
}
