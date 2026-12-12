//! One bot keeps project files and named task checkpoints across live routes.
use super::captp::{BOT, FRIEND, World, action};
use super::captp_direct::output;
use super::rig::{eventually, logged_lines};
use super::session_rig::{call, call_when_paced, run_within};
use rooms_testing::scratch::Scratch;
use serde_json::{Value, json};
use std::{path::Path, time::Duration};

fn create(label: &str, text: &str) -> Value {
	action("task-checkpoint", json!({"label":[label], "text":[text]}), &[])
}

fn update(handle: &str, revision: &str, text: &str) -> Value {
	action(
		"task-checkpoint",
		json!({"handle":[handle], "revision":[revision], "text":[text]}),
		&[],
	)
}

fn read(handle: &str) -> Value {
	action("task-checkpoint", json!({"handle":[handle]}), &[])
}

fn result(project: &Path, action: usize) -> Value {
	let bytes = std::fs::read(project.join(format!("act-{action}.out"))).unwrap();
	serde_json::from_slice(&bytes).unwrap()
}

#[test]
fn a_bot_keeps_its_workspace_and_named_task_across_rooms_dms_and_restart() {
	let world = World::new("bot-shared-workdir");
	let second_room = "other-room";
	for (peer, nick) in world.fixture.peers.iter().zip([BOT, FRIEND]) {
		let joined = call(
			&peer.state,
			"join",
			json!({"locator": [world.fixture.locator], "nick": [nick], "room": [second_room]}),
		);
		assert_eq!(joined["joined"][0]["room"], second_room, "{joined}");
	}
	let project = Scratch::create("bot-project");
	let prompt = project.join("prompt.txt");
	std::fs::write(project.join("review.txt"), "release notes").unwrap();
	let bot = world
		.rig
		.serve_linked(&world.fixture.peers[0].link, json!({"workdir": [project.as_ref()]}));
	assert_eq!(
		world.rig.status()["agent"]["workdir"],
		json!(project.canonicalize().unwrap())
	);

	let release = "Progress: draft prepared.\nNext: review the release notes.";
	let build = "Progress: package built.\nNext: sign the artifact.";
	let release_row = json!({"label":"Release review","revision":1,"text":release});
	let updated = "Progress: review finished.\nNext: publish the release.";
	let updated_row = json!({"label":"Release review","revision":2,"text":updated});
	let build_row = json!({"label":"Build","revision":1,"text":build});
	world.room(&format!(
		"@{BOT} act:{}",
		json!([
			create("Release review", release),
			create("Build", build),
			create("Release review", release),
		])
	));
	world.await_line("room", "exit=0 exit=0 exit=0");
	let release_created = result(&project, 0);
	let build_created = result(&project, 1);
	assert_eq!(release_created["checkpoint"], release_row);
	assert_eq!(result(&project, 2), release_created);
	assert_eq!(build_created["checkpoint"], build_row);
	let release_handle = release_created["handle"].as_str().unwrap();
	let build_handle = build_created["handle"].as_str().unwrap();
	assert_ne!(release_handle, build_handle);

	// A running bot uses its launch selection even if the next startup's
	// settings are edited in the meantime.
	let settings_path = world.rig.dir.join("config.json");
	let settings = std::fs::read(&settings_path).unwrap();
	let mut modified: Value = serde_json::from_slice(&settings).unwrap();
	modified["workdir"] = json!(world.rig.dir);
	std::fs::write(&settings_path, serde_json::to_vec(&modified).unwrap()).unwrap();
	let send = action(
		"send",
		json!({"file":["review.txt"],"text":["project review file"]}),
		&[],
	);
	let sent = call_when_paced(
		world.friend(),
		"reply",
		json!({"room": [second_room], "text": [format!("@{BOT} act:{}", json!([read(release_handle), send, update(release_handle, "1", updated), update(release_handle, "1", updated)]))]}),
	);
	assert_eq!(sent["status"], "committed", "{sent}");
	eventually("all actions in the second room", || {
		project.join("act-3.out").exists().then_some(())
	});
	assert_eq!(
		result(&project, 1)["files"],
		"complete",
		"send stderr: {}",
		std::fs::read_to_string(project.join("act-1.err")).unwrap()
	);
	world.await_line("room", "exit=0 exit=0 exit=0 exit=0");
	world.await_line("room", "project review file");
	assert_eq!(result(&project, 0)["checkpoint"], release_row);
	assert_eq!(result(&project, 2)["checkpoint"], updated_row);
	assert_eq!(result(&project, 3)["checkpoint"], updated_row);
	std::fs::write(settings_path, settings).unwrap();
	world.stopped(bot);

	let bot = world.serve();
	let private = "DM-only sentinel";
	world.dm(&format!(
		"act:{}",
		json!([
			update(release_handle, "1", private),
			read(release_handle),
			read(build_handle),
			read("task_00000000000000000000000000000000"),
			action("task-checkpoint", json!({}), &[]),
		])
	));
	world.await_line("direct", "exit=1 exit=0 exit=0 exit=1 exit=1");
	assert_eq!(result(&project, 1)["checkpoint"], updated_row);
	assert_eq!(result(&project, 2)["checkpoint"], build_row);
	assert_eq!(
		logged_lines(&project, "opens.log")
			.iter()
			.filter(|entry| entry.starts_with("new "))
			.count(),
		3
	);
	let dm_prompt = std::fs::read_to_string(&prompt).unwrap();
	assert!(dm_prompt.contains(private), "{dm_prompt}");
	world.stopped(bot);

	let bot = world
		.rig
		.serve_linked(&world.fixture.peers[0].link, json!({"no-workdir": []}));
	assert!(world.rig.status()["agent"].get("workdir").is_none());
	world.room(&format!("@{BOT} act:{}", json!([read(release_handle)])));
	world.await_line("room", "exit=0");
	assert_eq!(output(&world, 0)["checkpoint"], updated_row);
	let managed_prompt = std::fs::read_to_string(
		std::fs::read_dir(world.rig.dir.join("work"))
			.unwrap()
			.flatten()
			.map(|entry| entry.path().join("prompt.txt"))
			.find(|path| path.is_file())
			.unwrap(),
	)
	.unwrap();
	assert!(!managed_prompt.contains(private), "{managed_prompt}");
	assert_eq!(std::fs::read_to_string(&prompt).unwrap(), dm_prompt);
	world.stopped(bot);
	world.finish();
}

fn active_token(work: &Path, file: &Path, prompt_text: &str) -> String {
	eventually("the token for the current ask", || {
		let prompt = std::fs::read_to_string(work.join("prompt.txt")).ok()?;
		if !prompt.contains(prompt_text) {
			return None;
		}
		let current: Value = serde_json::from_slice(&std::fs::read(file).ok()?).ok()?;
		let token = current["route"]["token"].as_str()?;
		prompt.contains(token).then(|| token.to_owned())
	})
}

#[test]
fn a_task_handle_must_come_from_the_current_ask_under_its_original_access() {
	let world = World::new("bot-checkpoint-access");
	run_within(Duration::from_secs(35), async {
		let (issuer, grants, terms) = world.issuer().await;
		let first = grants.issue("checkpoint first", &terms).await.unwrap();
		let second = grants.issue("checkpoint replacement", &terms).await.unwrap();
		let bot = world.rig.serve_linked(&first.link, json!({"session-scope":["bot"]}));
		let work = world.rig.dir.join("agent-workspace");
		let file = world.rig.dir.join("turns/~agent.json");
		world.room(&format!("@{BOT} wait-file:check handle admission"));
		let token = active_token(&work, &file, "check handle admission");
		let (created, ok) = world.rig.run_shared_turn(
			&file,
			"task-checkpoint",
			json!({"label":["Review"],"text":["First draft"],"turn":[token]}),
		);
		assert!(ok, "{created}");
		let handle = created["handle"].as_str().unwrap();

		let (refused, ok) =
			world
				.rig
				.run_shared_turn(&file, "task-checkpoint", json!({"handle":[handle],"turn":[token]}));
		assert!(!ok, "a handle absent from the ask was accepted: {refused}");
		std::fs::write(work.join("release"), "").unwrap();
		world.await_line("room", "check handle admission");
		world.stopped(bot);
		std::fs::remove_file(work.join("release")).unwrap();

		let bot = world.rig.serve_replacing(&second.link);
		let ask = format!("check replacement access {handle}");
		world.room(&format!("@{BOT} wait-file:{ask}"));
		let token = active_token(&work, &file, &ask);
		let (refused, ok) =
			world
				.rig
				.run_shared_turn(&file, "task-checkpoint", json!({"handle":[handle],"turn":[token]}));
		assert!(!ok, "a handle under the replaced access was accepted: {refused}");
		let (created, ok) = world.rig.run_shared_turn(
			&file,
			"task-checkpoint",
			json!({"label":["Review"],"text":["New draft"],"turn":[token]}),
		);
		assert!(ok, "{created}");
		world.stopped(bot);
		grants.revoke(&first.name).await.unwrap();
		issuer.close(glowcap::PendingWork::Cancel).await.unwrap();
	});
	world.finish();
}
