//! The provider session follows the bot, while local tool authority follows a turn.
use super::captp::{BOT, FRIEND, World};
use super::mcp;
use super::rig::{eventually, logged_lines};
use super::session_rig::{call, call_when_paced, run_within};
use serde_json::{Value, json};
use std::{
	path::{Path, PathBuf},
	time::Duration,
};

fn current(file: &Path) -> Option<Value> {
	serde_json::from_slice(&std::fs::read(file).ok()?).ok()
}

fn text(file: PathBuf) -> String {
	std::fs::read_to_string(file).unwrap()
}

fn prompt_token(work: &Path) -> Option<String> {
	let prompt = std::fs::read_to_string(work.join("prompt.txt")).ok()?;
	prompt.lines().find_map(|line| {
		line.strip_prefix("For Rooms action commands in this turn use --turn ")?
			.strip_suffix('.')
			.map(str::to_owned)
	})
}

#[test]
fn one_agent_reuses_its_process_and_routes_each_turn_after_a_switch() {
	let world = World::new("bot-shared-agent");
	let previous = world.serve();
	world.dm("reply:previous separate DM");
	world.await_line("direct", "previous separate DM");
	world.stopped(previous);
	let second_room = "another-room";
	for (peer, nick) in world.fixture.peers.iter().zip([BOT, FRIEND]) {
		let joined = call(
			&peer.state,
			"join",
			json!({"locator":[world.fixture.locator], "nick":[nick], "room":[second_room]}),
		);
		assert_eq!(joined["joined"][0]["room"], second_room, "{joined}");
	}

	let bot = world
		.rig
		.serve_linked(&world.fixture.peers[0].link, json!({"session-scope": ["bot"]}));
	assert_eq!(world.rig.status()["agent"]["session_scope"], "bot");
	let work = world.rig.dir.join("agent-workspace");
	assert_eq!(world.rig.status()["agent"]["workdir"], json!(work));
	let file = world.rig.dir.join("turns/~agent.json");
	world.room(&format!("@{BOT} wait-file:the room reply"));
	eventually("the room turn to wait", || {
		work.join("waiting.marker").exists().then_some(())
	});
	let before = current(&file).unwrap();
	let pid = text(work.join("harness.pid"));
	let opens = logged_lines(&work, "opens.log");
	assert_eq!(opens.len(), 1);
	let session = opens[0].strip_prefix("new ").unwrap();

	let token = prompt_token(&work).unwrap();
	assert_eq!(before["route"]["token"], token);
	let mut client = mcp::Client::start(&world.rig.dir, &file);
	let offered = client.request("tools/list", json!({}));
	assert!(!offered.to_string().contains(&token));
	let members = offered["tools"]
		.as_array()
		.unwrap()
		.iter()
		.find(|tool| tool["name"] == "members")
		.unwrap();
	assert!(members["inputSchema"]["properties"].get("turn").is_none(), "{members}");
	let roster = client.request("tools/call", json!({"name":"members","arguments":{}}));
	assert_eq!(roster["isError"], false, "{roster}");
	assert!(
		roster["content"][0]["text"].as_str().unwrap().contains(FRIEND),
		"{roster}"
	);
	let invalid = client.request("tools/call", json!({"name":"say","arguments":{"text":"-"}}));
	assert_eq!(invalid["isError"], true);
	// An ACP agent that forwards no environment still sees the turn's tools,
	// and a relative path resolves in the turn's directory, not the server's.
	let mut acp = mcp::Client::start_acp(&world.rig.dir, &file, &world.rig.dir.join("elsewhere"));
	assert_eq!(acp.request("tools/list", json!({}))["tools"], offered["tools"]);
	std::fs::write(work.join("note.txt"), "a relative file").unwrap();
	let sent = acp.request("tools/call", json!({"name":"send","arguments":{"file":["note.txt"]}}));
	assert_eq!(sent["isError"], false, "{sent}");
	acp.finish();
	// A line past the limit is refused and skipped, and the server keeps serving.
	client.write_raw(&vec![b'x'; 4 * 1024 * 1024 + 2]);
	client.write_raw(b"\n");
	let refused = client.next_line();
	assert_eq!(refused["error"]["code"], -32700, "{refused}");
	assert_eq!(refused["id"], Value::Null);
	assert_eq!(client.request("ping", json!({})), json!({}));
	let (landscape, ok) = world.rig.run_shared_turn(&file, "workspace", json!({"turn":[token]}));
	assert!(ok, "{landscape}");
	let conversations = landscape["workspace"]["conversations"].to_string();
	assert!(
		conversations.contains(second_room) && conversations.contains("direct"),
		"{landscape}"
	);
	let handoff = "Let's continue the review here in DM.";
	let (sent, ok) = world
		.rig
		.run_shared_turn(&file, "say", json!({"turn":[token],"dm":[FRIEND],"text":[handoff]}));
	assert!(ok, "{sent}");
	world.await_line("direct", handoff);
	assert_eq!(world.count("room", handoff), 0);
	world.dm(r#"act:[{"after":"finish-direct"}]"#);
	eventually("the DM to queue behind the room turn", || {
		(world.rig.status()["status"]["open_turns"].as_u64()? == 2).then_some(())
	});
	assert_eq!(current(&file).unwrap(), before, "queued DM took the room's turn");
	std::fs::write(work.join("release"), "").unwrap();
	world.await_line("room", "the room reply");
	let direct = eventually("the same worker to take the DM", || {
		current(&file).filter(|active| active["route"]["conversation"] != before["route"]["conversation"])
	});
	let direct_token = eventually("the DM prompt to carry its own token", || {
		prompt_token(&work).filter(|token| direct["route"]["token"] == *token)
	});
	assert_eq!(text(work.join("harness.pid")), pid);
	assert_eq!(logged_lines(&work, "opens.log"), opens);
	client.changed();
	// The client has not listed again, so its tools are still the room turn's.
	let stale = client.request(
		"tools/call",
		json!({"name":"say","arguments":{"text":"stale room action"}}),
	);
	assert_eq!(stale["isError"], true, "{stale}");
	let refusal: Value = serde_json::from_str(stale["content"][0]["text"].as_str().unwrap()).unwrap();
	assert!(
		refusal["error"]["message"]
			.as_str()
			.unwrap()
			.contains("has not listed the Rooms tools for the current turn"),
		"{stale}"
	);
	assert_eq!(refusal["error"]["class"], "stale", "{stale}");
	assert_eq!(refusal["error"]["retry"], "after-state-change", "{stale}");
	let changed = client.request("tools/list", json!({}));
	assert!(
		changed["tools"]
			.as_array()
			.unwrap()
			.iter()
			.all(|tool| tool["name"] != "members")
	);
	let actions = client.request("tools/call", json!({"name":"actions","arguments":{}}));
	assert_eq!(actions["isError"], false, "{actions}");
	let denied = client.request("tools/call", json!({"name":"members","arguments":{}}));
	assert_eq!(denied["isError"], true, "{denied}");
	assert!(
		denied["content"][0]["text"]
			.as_str()
			.unwrap()
			.contains("members is unavailable in this Rooms turn"),
		"{denied}"
	);
	let (refusal, ok) = world.rig.run_shared_turn(
		&file,
		"say",
		json!({"turn":[before["route"]["token"]],"text":["stale room action"]}),
	);
	assert!(!ok, "{refusal}");
	let (posted, ok) =
		world
			.rig
			.run_shared_turn(&file, "say", json!({"turn":[direct_token],"text":["only in the DM"]}));
	assert!(ok, "{posted}");
	world.await_line("direct", "only in the DM");
	// A shell command's relative path resolves in the command's own directory.
	std::fs::create_dir_all(work.join("nested")).unwrap();
	std::fs::write(work.join("nested/inner.txt"), "a nested file").unwrap();
	let (nested, ok) = world.rig.run_shared_turn_in(
		&file,
		Some(&work.join("nested")),
		"send",
		json!({"turn":[direct_token],"text":["from a subdirectory"],"file":["inner.txt"]}),
	);
	assert!(ok, "{nested}");
	world.await_line("direct", "from a subdirectory");
	std::fs::write(work.join("finish-direct"), "").unwrap();
	world.await_line("direct", "after");
	client.changed();
	assert_eq!(client.request("tools/list", json!({}))["tools"], json!([]));
	client.finish();
	assert_eq!(world.count("room", "only in the DM"), 0);
	assert_eq!(world.count("direct", "stale room action"), 0);
	let sent = call_when_paced(
		world.friend(),
		"reply",
		json!({"room":[second_room], "text":[format!("@{BOT} reply:the second room reply")]}),
	);
	assert_eq!(sent["status"], "committed", "{sent}");
	world.await_line("room", "the second room reply");
	assert_eq!(text(work.join("harness.pid")), pid);
	assert_eq!(logged_lines(&work, "opens.log"), opens);
	world.stopped(bot);

	let bot = world.serve();
	world.room(&format!("@{BOT} reply:continued after restart"));
	world.await_line("room", "continued after restart");
	assert_ne!(text(work.join("harness.pid")), pid);
	assert_eq!(
		logged_lines(&work, "opens.log"),
		[opens[0].clone(), format!("resume {session}")]
	);
	world.stopped(bot);
	world.finish();
}

#[test]
fn a_shared_agent_keeps_its_saved_session_when_the_adapter_reports_a_different_id() {
	let world = World::new("bot-shared-session-mismatch");
	let bot = world
		.rig
		.serve_linked(&world.fixture.peers[0].link, json!({"session-scope": ["bot"]}));
	world.room(&format!("@{BOT} reply:the original reply"));
	world.await_line("room", "the original reply");
	world.stopped(bot);

	let work = world.rig.dir.join("agent-workspace");
	let saved = world.rig.dir.join("shared-session.json");
	let original = current(&saved).unwrap();
	let session = original["id"].as_str().unwrap();
	let mismatch = work.join("mismatch-resume");
	std::fs::write(&mismatch, []).unwrap();
	let bot = world.serve();
	world.dm("reply:the mismatched prompt");
	world.await_line(
		"direct",
		"I could not answer that: the adapter did not confirm the saved shared agent session. Ask the bot operator to check it before sending your message again.",
	);
	assert_eq!(current(&saved).unwrap(), original);
	assert_eq!(logged_lines(&work, "prompts.log").len(), 1);

	std::fs::remove_file(mismatch).unwrap();
	world.dm("reply:the original session resumed");
	world.await_line("direct", "the original session resumed");
	assert_eq!(
		logged_lines(&work, "opens.log"),
		[
			format!("new {session}"),
			format!("resume {session}"),
			format!("resume {session}")
		]
	);
	assert_eq!(current(&saved).unwrap(), original);
	world.stopped(bot);
	world.finish();
}

#[test]
fn a_crash_retires_the_shared_turn_before_any_recovered_turn_can_act() {
	let world = World::new("bot-shared-agent-crash");
	let mut bot = world
		.rig
		.serve_linked(&world.fixture.peers[0].link, json!({"session-scope":["bot"]}));
	let file = world.rig.dir.join("turns/~agent.json");
	world.room(&format!("@{BOT} wait-file:interrupted turn"));
	let active = eventually("the turn to publish its authority", || current(&file));
	let work = world.rig.dir.join("agent-workspace");
	eventually("the first prompt to reach the provider", || {
		work.join("waiting.marker").exists().then_some(())
	});
	let mut client = mcp::Client::start(&world.rig.dir, &file);
	assert!(
		!client.request("tools/list", json!({}))["tools"]
			.as_array()
			.unwrap()
			.is_empty()
	);
	let opens = logged_lines(&work, "opens.log");
	let [opened] = opens.as_slice() else {
		panic!("the provider did not open exactly one session: {opens:?}");
	};
	let session = opened.strip_prefix("new ").unwrap();
	assert_eq!(
		current(&world.rig.dir.join("shared-session.json")).unwrap()["id"],
		session
	);
	bot.kill();
	bot.process.wait();
	assert!(
		file.exists(),
		"the crashed process must leave the old turn file for this proof"
	);
	let old = json!({"turn":[active["route"]["token"]],"text":["post after the crash"]});
	let (refusal, ok) = world.rig.run_shared_turn(&file, "say", old.clone());
	assert!(!ok, "{refusal}");

	let bot = world.serve();
	let restored = eventually("recovery to replace the tool generation", || {
		current(&file).filter(|new| new["generation"] != active["generation"])
	});
	assert_eq!(restored["id"], active["id"]);
	// The client listed the interrupted turn's tools, and the recovered turn has a new generation.
	let stale = client.request(
		"tools/call",
		json!({"name":"say","arguments":{"text":"post after the crash"}}),
	);
	assert_eq!(stale["isError"], true);
	let refusal: Value = serde_json::from_str(stale["content"][0]["text"].as_str().unwrap()).unwrap();
	assert!(
		refusal["error"]["message"].as_str().unwrap().contains("has not listed"),
		"{stale}"
	);
	assert_eq!(refusal["error"]["class"], "stale", "{stale}");
	assert_eq!(refusal["error"]["retry"], "after-state-change", "{stale}");
	client.finish();
	let (refusal, ok) = world.rig.run_shared_turn(&file, "say", old);
	assert!(!ok, "{refusal}");
	std::fs::write(work.join("release"), []).unwrap();
	world.await_line("room", "interrupted turn");
	assert_eq!(
		logged_lines(&work, "opens.log"),
		[opened.clone(), format!("resume {session}")]
	);
	world.stopped(bot);
	assert_eq!(world.count("room", "post after the crash"), 0);
	world.finish();
}

#[test]
fn a_shared_thread_does_not_prompt_until_its_session_can_be_saved() {
	let world = World::new("bot-shared-session-unwritable");
	let bot = world
		.rig
		.serve_linked(&world.fixture.peers[0].link, json!({"session-scope":["bot"]}));
	let slot = world.rig.dir.join("shared-session.json");
	std::fs::create_dir(&slot).unwrap();
	let work = world.rig.dir.join("agent-workspace");
	world.room(&format!("@{BOT} reply:the refused prompt"));
	world.await_line(
		"room",
		"I could not answer that: the bot could not save the shared agent session.",
	);
	assert!(!work.join("prompt.txt").exists());
	assert_eq!(logged_lines(&work, "runs.log").len(), 1);
	assert!(world.rig.log().contains("could not keep shared-session.json"));
	let status = world.rig.status();
	assert!(
		status["status"]["unanswered"]["message"]
			.as_str()
			.is_some_and(|text| text.contains("Check bot.log for the shared-session.json failure")),
		"{status}"
	);

	std::fs::remove_dir(slot).unwrap();
	world.dm("reply:a new ask after repairing the bot state");
	world.await_line("direct", "a new ask after repairing the bot state");
	assert_eq!(world.count("room", "the refused prompt"), 0);
	assert_eq!(logged_lines(&work, "runs.log").len(), 2);
	world.stopped(bot);
	world.finish();
}

#[test]
fn replacing_access_starts_a_shared_provider_session_without_the_old_grants_context() {
	let world = World::new("bot-shared-grant-rotation");
	run_within(Duration::from_secs(25), async {
		let (issuer, grants, terms) = world.issuer().await;
		let first = grants.issue("shared first", &terms).await.unwrap();
		let second = grants.issue("shared replacement", &terms).await.unwrap();
		let bot = world.rig.serve_linked(&first.link, json!({"session-scope":["bot"]}));
		world.dm("reply:private work under the old access");
		world.await_line("direct", "private work under the old access");
		world.stopped(bot);

		let bot = world.rig.serve_replacing(&second.link);
		world.dm_again("reply:work under the new access");
		world.await_line("direct", "work under the new access");
		let work = world.rig.dir.join("agent-workspace");
		let opens = logged_lines(&work, "opens.log");
		assert_eq!(opens.len(), 2, "{opens:?}");
		assert!(opens.iter().all(|open| open.starts_with("new ")), "{opens:?}");
		assert!(!text(work.join("prompt.txt")).contains("private work under the old access"));
		world.stopped(bot);
		grants.revoke(&first.name).await.unwrap();
		issuer.close(glowcap::PendingWork::Cancel).await.unwrap();
	});
	world.finish();
}

#[test]
fn a_shared_bot_publishes_operator_access_before_its_first_message() {
	let world = World::new("bot-shared-idle");
	let link = world.rig.dir.join("operator.link");
	// The second attachment starts with an up-to-date activity cursor.
	// Force it to publish again without help from a new room event.
	let secret = world.rig.dir.join("operator.secret");
	for start in 0..2 {
		if start == 0 {
			std::fs::create_dir_all(&secret).unwrap();
		}
		if link.exists() {
			std::fs::remove_file(&link).unwrap();
		}
		let bot = world
			.rig
			.serve_linked(&world.fixture.peers[0].link, json!({"session-scope":["bot"]}));
		if start == 0 {
			eventually("the temporary failure to read the operator secret", || {
				world
					.rig
					.log()
					.contains("operator link unavailable on attachment")
					.then_some(())
			});
			std::fs::remove_dir(&secret).unwrap();
		}
		eventually("the idle bot's operator link", || {
			std::fs::read_to_string(&link)
				.ok()
				.filter(|value| value.starts_with("ocapn://"))
		});
		world.stopped(bot);
	}
	world.finish();
}
