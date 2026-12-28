//! Supervise only the process this start creates. Workspace and lifecycle leases
//! make concurrent starts explicit. Settings are durable before process launch.
use super::{Failure, Options, request, workspace};
use rooms_application::failure::{FailureCode, Retry};
use rooms_application::server::operations::listeners;
use rooms_platform::serving::{Family, Transport};
use rooms_services::session::Notice;
use serde_json::{Value, json};
use std::os::unix::process::CommandExt;
use std::{collections::BTreeMap, path::Path, process::Stdio, time::Duration};
use tokio::process::Command;

/// A directory whose saved session data this version cannot read, whether an
/// older workspace file or records the session refused at open. The words are
/// the catalog's, which `session serve` prints for the same code.
fn other_form() -> Failure {
	let definition = FailureCode::SessionStateUnreadable.definition();
	Failure::new(
		definition.code.wire(),
		definition.retry,
		format!("{} {}", definition.summary, definition.action.unwrap_or_default()),
	)
}

/// A session process that exited while starting. Its status names the cause
/// it refused with when it has one, and otherwise its log does.
fn exited(status: std::process::ExitStatus) -> Failure {
	if status.code() == Some(crate::STATE_UNREADABLE) {
		return other_form();
	}
	Failure::new(
		"closed",
		Retry::AfterStateChange,
		format!("session exited ({status}); inspect control.log"),
	)
}

/// Lay what this start names over what the workspace stored. A stored
/// listener option belongs to the transport it was given for, so a start
/// under another transport leaves it behind.
fn settle<'a>(
	settings: &mut BTreeMap<String, String>,
	supplied: impl Fn(&str) -> Option<&'a str>,
	running: bool,
) -> Result<(), Failure> {
	settings.entry("transport".into()).or_insert("iroh".into());
	// Every listener option the session reads, and its dial settings.
	for key in
		Transport::OPTIONS
			.iter()
			.copied()
			.chain(["relay-url", "relay-alias-url", "dial-transports", "ice-servers"])
	{
		if let Some(value) = supplied(key) {
			if running && settings.get(key).map(String::as_str) != Some(value) {
				return Err(Failure::invalid("stop the session before changing transport settings"));
			}
			settings.insert(key.into(), value.into());
		}
	}
	// An unknown transport keeps everything, and the session's own parse names it.
	if let Some(family) = settings
		.get("transport")
		.and_then(|name| listeners::Transport::parse(name))
		.map(Family::of)
	{
		settings.retain(|key, _| {
			let key = key.as_str();
			key == "transport"
				|| !Transport::OPTIONS.contains(&key)
				|| family.reads().contains(&key)
				|| supplied(key).is_some()
		});
	}
	Ok(())
}

pub async fn start(options: &Options) -> Result<Value, Failure> {
	// Resolve before creating state or launching a peer. Keep the original URL
	// in settings for relay derivation, but join with this resolved locator.
	let mut joining = options.clone();
	if let Some(locator) = options.get("locator") {
		joining
			.named
			.insert("locator".into(), vec![super::bootstrap::resolve(locator).await?]);
	}
	let state = options.state.clone();
	let lease = tokio::task::spawn_blocking(move || {
		rooms_platform::storage::Directory::open(state.join("lifecycle"), "lock").map_err(Failure::from)
	})
	.await
	.map_err(Failure::uncertain)??;
	let running = match tokio::net::UnixStream::connect(options.state.join("control.sock")).await {
		Ok(_) => true,
		Err(error)
			if matches!(
				error.kind(),
				std::io::ErrorKind::NotFound | std::io::ErrorKind::ConnectionRefused
			) =>
		{
			false
		}
		Err(error) => return Err(error.into()),
	};
	let state = options.state.clone();
	let supplied = options.clone();
	let settings = tokio::task::spawn_blocking(move || {
		use rooms_platform::storage::atomic;
		if state.join("state.json").exists() {
			return Err(other_form());
		}
		let path = state.join("peer-options.json");
		let raw = rooms_platform::storage::read(&path, 16 * 1024)
			.map_err(|e| Failure::new("storage", Retry::AfterStateChange, e))?;
		let mut settings: BTreeMap<String, String> = raw
			.map(|raw| serde_json::from_slice(&raw))
			.transpose()?
			.unwrap_or_default();
		settle(&mut settings, |key| supplied.get(key), running)?;
		if !settings.contains_key("relay-url")
			&& let Some(locator) = supplied.get("locator")
			&& (locator.starts_with("http://") || locator.starts_with("https://"))
		{
			let mut url = url::Url::parse(locator).map_err(Failure::invalid)?;
			url.set_scheme(if url.scheme() == "https" { "wss" } else { "ws" })
				.map_err(|_| Failure::invalid("invalid bootstrap scheme"))?;
			url.set_path("/relay");
			url.set_query(None);
			url.set_fragment(None);
			settings.insert("relay-url".into(), url.into());
		}
		let mut arguments = vec![format!("--state={}", state.display())];
		arguments.extend(settings.iter().map(|(key, value)| format!("--{key}={value}")));
		rooms_services::session::Config::parse(arguments, |key| std::env::var(key).ok()).map_err(Failure::invalid)?;
		let bytes = serde_json::to_vec(&settings)?;
		if !running {
			atomic::replace_at(&state, "peer-options.json", [&bytes[..]])
				.map_err(|e| Failure::uncertain(format!("{e:?}")))?;
		}
		Ok::<_, Failure>(settings)
	})
	.await
	.map_err(Failure::uncertain)??;
	// A connect probe does not send a mutating request or reinterpret errors.
	match tokio::net::UnixStream::connect(options.state.join("control.sock")).await {
		Ok(_) => {
			request(&options.state, json!({"verb":"status"})).await?;
		}
		Err(error)
			if matches!(
				error.kind(),
				std::io::ErrorKind::NotFound | std::io::ErrorKind::ConnectionRefused
			) =>
		{
			let executable = std::env::current_exe()?;
			let log = std::fs::OpenOptions::new()
				.create(true)
				.append(true)
				.open(options.state.join("control.log"))?;
			let mut launch = Command::new(executable);
			launch
				.arg(format!("--state={}", options.state.display()))
				.arg("--local-control");
			for (key, value) in settings {
				launch.arg(format!("--{key}={value}"));
			}
			launch
				.env(rooms_services::announce::PRIVATE_STARTUP, "1")
				.stdin(Stdio::null())
				.stdout(log.try_clone()?)
				.stderr(log)
				.current_dir(&options.state);
			launch.as_std_mut().process_group(0);
			let logged = log_length(&options.state)?;
			let mut child = launch.spawn()?;
			let started = async {
				let mut deadline = Some(tokio::time::Instant::now() + Duration::from_secs(30));
				loop {
					if let Some(status) = child.try_wait()? {
						return Err(exited(status));
					}
					if tokio::net::UnixStream::connect(options.state.join("control.sock"))
						.await
						.is_ok()
					{
						request(&options.state, json!({"verb":"status"})).await?;
						return Ok(());
					}
					if deadline.is_some_and(|deadline| tokio::time::Instant::now() >= deadline) {
						// A session collecting its stored records is starting, however
						// long that takes. Ending it here would discard the collection.
						if collecting(&options.state, logged)? {
							eprintln!("rooms session: still {}", Notice::COLLECTING);
							deadline = None;
							continue;
						}
						return Err(Failure::new(
							"timeout",
							Retry::AfterStateChange,
							"startup timed out; inspect control.log",
						));
					}
					tokio::time::sleep(Duration::from_millis(50)).await;
				}
			}
			.await;
			if let Err(error) = started {
				if child.try_wait()?.is_none() {
					child
						.kill()
						.await
						.map_err(|cleanup| Failure::uncertain(format!("{error}; cleanup: {cleanup}")))?;
				}
				return Err(error);
			}
		}
		Err(error) => return Err(error.into()),
	}
	drop(lease);
	if !options.values("room").is_empty() {
		workspace::join(&joining).await
	} else {
		// `--nick` alone names the home directory's nickname, which is checked
		// there like any other.
		if options.get("locator").is_some() || options.get("nick").is_some() {
			workspace::directory(&joining).await?;
		}
		request(&options.state, json!({"verb":"status"})).await
	}
}

fn log_length(state: &Path) -> std::io::Result<u64> {
	Ok(std::fs::metadata(state.join("control.log"))?.len())
}

/// Whether the session launched when its log held `from` bytes has said it
/// is collecting stored records.
fn collecting(state: &Path, from: u64) -> std::io::Result<bool> {
	use std::io::{Read, Seek, SeekFrom};
	let mut log = std::fs::File::open(state.join("control.log"))?;
	log.seek(SeekFrom::Start(from))?;
	let mut said = Vec::new();
	log.read_to_end(&mut said)?;
	Ok(String::from_utf8_lossy(&said).contains(Notice::COLLECTING))
}

pub fn state_path(root: &Path, nick: &str) -> Result<std::path::PathBuf, Failure> {
	if nick.is_empty()
		|| nick.len() > rooms_application::room::inbox::MAX_NICK
		|| !nick
			.bytes()
			.all(|c| c.is_ascii_alphanumeric() || c == b'_' || c == b'-')
	{
		return Err(Failure::invalid(
			"roster nicknames use letters, digits, underscore, or hyphen",
		));
	}
	Ok(root.join(nick))
}

#[cfg(test)]
mod tests {
	use super::*;

	/// The status the session process exits with for unreadable saved data is
	/// the one `session start` reads as that cause, and no other status is.
	#[test]
	fn a_session_that_refused_its_saved_data_is_reported_with_that_cause() {
		use std::os::unix::process::ExitStatusExt;
		let refused = exited(std::process::ExitStatus::from_raw(crate::STATE_UNREADABLE << 8));
		assert_eq!(refused.class, FailureCode::SessionStateUnreadable.wire());
		assert_eq!(refused.message, other_form().message);
		let failed = exited(std::process::ExitStatus::from_raw(1 << 8));
		assert_eq!(failed.class, "closed");
	}

	/// Only what this launch wrote counts: an earlier run's notice sits
	/// before the offset and says nothing about the session starting now.
	#[test]
	fn a_start_waits_only_on_a_collection_this_launch_announced() {
		let root = rooms_testing::scratch::Scratch::new("supervise-collecting");
		std::fs::create_dir_all(&*root).unwrap();
		let earlier = format!("rooms session: {}: 9 MiB\n", Notice::COLLECTING);
		std::fs::write(root.join("control.log"), &earlier).unwrap();
		let from = log_length(&root).unwrap();
		assert_eq!(from, earlier.len() as u64);
		assert!(!collecting(&root, from).unwrap());
		let notice = Notice::Recovery(rooms_platform::storage::session::Recovery::Collecting(9 << 20));
		std::fs::write(root.join("control.log"), format!("{earlier}rooms session: {notice}\n")).unwrap();
		assert!(collecting(&root, from).unwrap());
	}

	fn settled(stored: &[(&str, &str)], named: &[(&str, &str)]) -> Vec<(String, String)> {
		let mut settings = stored.iter().map(|(k, v)| ((*k).to_owned(), (*v).to_owned())).collect();
		let supplied = |key: &str| named.iter().find(|(k, _)| *k == key).map(|(_, v)| *v);
		settle(&mut settings, supplied, false).unwrap();
		settings.into_iter().collect()
	}

	fn pairs(rows: &[(&str, &str)]) -> Vec<(String, String)> {
		rows.iter().map(|(k, v)| ((*k).to_owned(), (*v).to_owned())).collect()
	}

	#[test]
	fn a_start_under_another_transport_leaves_the_stored_listener_options_behind() {
		let stored = [
			("dial-transports", "iroh"),
			("reachability", "direct"),
			("transport", "iroh"),
		];
		assert_eq!(settled(&stored, &[]), pairs(&stored));
		assert_eq!(
			settled(&stored, &[("transport", "tcp"), ("port", "0")]),
			pairs(&[("dial-transports", "iroh"), ("port", "0"), ("transport", "tcp")])
		);
		// What this start names is kept for the session's parse to refuse.
		assert_eq!(
			settled(&[], &[("transport", "tcp"), ("reachability", "direct")]),
			pairs(&[("reachability", "direct"), ("transport", "tcp")])
		);
		assert_eq!(
			settled(&[("port", "7000")], &[("transport", "carrier-pigeon")]),
			pairs(&[("port", "7000"), ("transport", "carrier-pigeon")])
		);
	}
}
