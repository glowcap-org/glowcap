//! Roster composition only. Every member uses the ordinary peer lifecycle and
//! application commands. Harness/model scheduling stays outside the product.
use super::{Failure, Options, execute, request, supervise};
use futures_util::{StreamExt, TryStreamExt, stream};
use rooms_application::failure::Retry;
use rooms_application::room::inbox::{nick_key, nick_refusal};
use rooms_platform::storage::Directory;
use serde_json::{Value, json};
use std::collections::BTreeSet;

const ROSTER_LOCK: &str = "roster.lock";
const MAX_ROSTER_BYTES: usize = 16 * 1024;

pub async fn run(options: &Options) -> Result<Value, Failure> {
	match options.verb.as_str() {
		"team-start" => start(options).await,
		"team-status" | "team-stop" => {
			let root = options.state.clone();
			let stopping = options.verb == "team-stop";
			let (bytes, _lease) = tokio::task::spawn_blocking(move || {
				// A saved roster is immutable. Read it before taking the stop lease so
				// asking about an unknown team never creates its state directory.
				let bytes = rooms_platform::storage::read(&root.join("roster.json"), MAX_ROSTER_BYTES)
					.map_err(|e| Failure::new("storage", Retry::AfterStateChange, e))?
					.ok_or_else(|| Failure::invalid("no roster in this directory"))?;
				let lease = stopping.then(|| Directory::open(root, ROSTER_LOCK)).transpose()?;
				Ok::<_, Failure>((bytes, lease))
			})
			.await
			.map_err(Failure::uncertain)??;
			let roster: Value = serde_json::from_slice(&bytes)?;
			let members = roster["members"]
				.as_array()
				.ok_or_else(|| Failure::invalid("roster lacks members"))?;
			// Keep shutdown ordered. Independent status reads can overlap, with
			// a bounded number of open control sockets and stable roster order.
			let results: Vec<_> = stream::iter(members)
				.map(|member| report(options, member, stopping))
				.buffered(if stopping { 1 } else { 8 })
				.try_collect()
				.await?;
			Ok(json!({"ok":results.iter().all(|r|r["ok"] == true),"members":results}))
		}
		_ => Err(Failure::invalid("unknown team operation")),
	}
}

async fn report(options: &Options, member: &Value, stopping: bool) -> Result<Value, Failure> {
	let nick = member
		.as_str()
		.ok_or_else(|| Failure::invalid("invalid roster nickname"))?;
	let state = supervise::state_path(&options.state, nick)?;
	let result = if stopping {
		let mut peer = options.clone();
		peer.state = state;
		peer.verb = "stop".into();
		execute(&peer)
			.await
			.map(|reply| json!({"nick":nick,"ok":true,"result":reply}))
	} else {
		request(&state, json!({"verb":"member-status"}))
			.await
			.map(|mut status| {
				status["nick"] = json!(nick);
				status
			})
	};
	Ok(result.unwrap_or_else(|error| json!({"nick":nick,"ok":false,"error":error})))
}

async fn start(options: &Options) -> Result<Value, Failure> {
	let lead = options
		.get("lead")
		.ok_or_else(|| Failure::invalid("--lead is required"))?;
	let mut nicks = vec![lead.to_owned()];
	nicks.extend(options.values("member"));
	let max = options.number("max", 4)?;
	if max == 0 || nicks.len() as u64 > max {
		return Err(Failure::exhausted("roster exceeds --max, including its lead"));
	}
	if nicks.len() < 2 {
		return Err(Failure::invalid("a team needs at least one --member"));
	}
	if nicks.len() > 64 {
		return Err(Failure::exhausted("roster exceeds 64 peers"));
	}
	let mut seen = BTreeSet::new();
	for nick in &nicks {
		supervise::state_path(&options.state, nick)?;
		if let Some(reason) = nick_refusal(nick) {
			return Err(Failure::invalid(reason));
		}
		if !seen.insert(nick_key(nick)) {
			return Err(Failure::invalid(format!("duplicate roster nickname: {nick}")));
		}
	}
	if options.values("room").is_empty() || options.get("locator").is_none() {
		return Err(Failure::invalid("team-start needs --room and --locator"));
	}
	let root = options.state.clone();
	let roster = json!({"lead":lead,"members":nicks,"rooms":options.values("room"),"locator":options.get("locator")});
	let encoded = serde_json::to_vec(&roster)?;
	if encoded.len() > MAX_ROSTER_BYTES {
		return Err(Failure::exhausted("roster exceeds its byte budget"));
	}
	let lease = tokio::task::spawn_blocking(move || {
		let lease = Directory::open(root, ROSTER_LOCK)?;
		let old = rooms_platform::storage::read(&lease.path().join("roster.json"), MAX_ROSTER_BYTES)
			.map_err(|e| Failure::new("storage", Retry::AfterStateChange, e))?;
		if let Some(old) = old {
			if serde_json::from_slice::<Value>(&old)? != serde_json::from_slice::<Value>(&encoded)? {
				return Err(Failure::invalid(
					"this directory owns a different roster; use its existing roster or a new --dir",
				));
			}
		} else {
			rooms_platform::storage::atomic::replace(&lease, "roster.json", [&encoded[..]])
				.map_err(|e| Failure::uncertain(format!("{e:?}")))?;
		}
		Ok::<_, Failure>(lease)
	})
	.await
	.map_err(Failure::uncertain)??;
	let mut started = Vec::new();
	for nick in &nicks {
		let mut peer = options.clone();
		peer.verb = "start".into();
		peer.state = supervise::state_path(&options.state, nick)?;
		peer.named.insert("nick".into(), vec![nick.clone()]);
		peer.named.insert("exact-nick".into(), vec!["true".into()]);
		if let Err(mut error) = supervise::start(&peer).await {
			error.message = format!(
				"starting {nick}: {}; already started: {}; those peers remain available through team-status/team-stop",
				error.message,
				started.join(", ")
			);
			return Err(error);
		}
		started.push(nick.clone());
	}
	drop(lease);
	Ok(
		json!({"ok":true,"lead":lead,"members":nicks,"rooms":options.values("room"),
        "directory":options.state,"hint":"Run one model consumer per member using rooms-peer tick or listen. Starting peers does not start models."}),
	)
}

#[cfg(test)]
mod tests {
	use super::*;
	use rooms_testing::scratch::Scratch;

	fn options(root: &std::path::Path, verb: &str) -> Options {
		Options {
			verb: verb.into(),
			state: root.to_owned(),
			named: Default::default(),
			arguments: Vec::new(),
		}
	}

	#[tokio::test]
	async fn reserved_and_case_equivalent_members_fail_before_writing_a_roster() {
		let root = Scratch::new("team-nickname");
		let mut start = options(&root, "team-start");
		start.named.insert("lead".into(), vec!["Alice".into()]);
		start.named.insert("room".into(), vec!["workshop".into()]);
		start.named.insert("locator".into(), vec!["unused".into()]);
		for (nick, reason) in [
			("aLiCe", "duplicate roster nickname: aLiCe".to_owned()),
			("HERE", nick_refusal("HERE").unwrap().to_string()),
		] {
			start.named.insert("member".into(), vec![nick.into()]);
			assert_eq!(run(&start).await.unwrap_err().message, reason);
			assert!(!root.exists());
		}
	}

	#[tokio::test]
	async fn status_reads_independent_members_together_and_preserves_roster_order() {
		use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
		let root = Scratch::new("team-status-fanout");
		std::fs::create_dir_all(root.join("first")).unwrap();
		std::fs::create_dir(root.join("second")).unwrap();
		std::fs::write(root.join("roster.json"), br#"{"members":["first","second"]}"#).unwrap();
		let first = tokio::net::UnixListener::bind(root.join("first/control.sock")).unwrap();
		let second = tokio::net::UnixListener::bind(root.join("second/control.sock")).unwrap();
		let accept = async |listener: tokio::net::UnixListener| {
			let (peer, _) = listener.accept().await.unwrap();
			let mut peer = BufReader::new(peer);
			let mut line = String::new();
			peer.read_line(&mut line).await.unwrap();
			assert_eq!(
				serde_json::from_str::<Value>(&line).unwrap(),
				json!({"verb":"member-status"})
			);
			peer.into_inner()
		};
		let serve = async {
			let (mut first, mut second) = tokio::join!(accept(first), accept(second));
			let reply = b"{\"ok\":true,\"rooms\":[],\"inbox\":{\"remaining\":0,\"gap\":null}}\n";
			second.write_all(reply).await.unwrap();
			first.write_all(reply).await.unwrap();
		};
		let status = options(&root, "team-status");
		let (result, ()) = tokio::time::timeout(std::time::Duration::from_secs(3), async {
			tokio::join!(run(&status), serve)
		})
		.await
		.unwrap();
		let output = result.unwrap();
		assert_eq!(output["members"][0]["nick"], "first");
		assert_eq!(output["members"][1]["nick"], "second");
	}

	#[tokio::test]
	async fn team_stop_needs_the_roster_lease_and_holds_it_while_stopping_a_peer() {
		let root = Scratch::new("team-stop");
		let stop = options(&root, "team-stop");
		assert_eq!(run(&stop).await.unwrap_err().message, "no roster in this directory");
		assert!(!root.exists());
		let lease = Directory::open(root.to_path_buf(), ROSTER_LOCK).unwrap();
		std::fs::write(root.join("roster.json"), br#"{"members":["Alice"]}"#).unwrap();
		assert_eq!(run(&stop).await.unwrap_err().class, "in-use");
		let status = run(&options(&root, "team-status")).await.unwrap();
		assert_eq!(status["members"][0]["nick"], "Alice");
		drop(lease);
		std::fs::create_dir(root.join("Alice")).unwrap();
		let socket = root.join("Alice/control.sock");
		let listener = tokio::net::UnixListener::bind(&socket).unwrap();
		let peer = async {
			use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
			let (stream, _) = listener.accept().await.unwrap();
			let mut stream = BufReader::new(stream);
			let mut line = String::new();
			stream.read_line(&mut line).await.unwrap();
			assert_eq!(serde_json::from_str::<Value>(&line).unwrap()["verb"], "stop");
			assert!(matches!(
				Directory::open(root.to_path_buf(), ROSTER_LOCK),
				Err(rooms_platform::storage::StorageError::InUse(_))
			));
			std::fs::remove_file(socket).unwrap();
			stream.get_mut().write_all(b"{\"ok\":true}\n").await.unwrap();
		};
		let (stopped, ()) = tokio::time::timeout(std::time::Duration::from_secs(3), async {
			tokio::join!(run(&stop), peer)
		})
		.await
		.unwrap();
		assert_eq!(stopped.unwrap()["ok"], true);
		Directory::open(root.to_path_buf(), ROSTER_LOCK).unwrap();
	}
}
