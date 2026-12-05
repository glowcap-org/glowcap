//! A turn starts a command that outlives it, on a real Rooms session. The
//! command opens under the turn's transcript, which stays open as idle until
//! the command ends, or on a line of its own when the turn shows none. Its
//! agent reads what it printed, and it ends when it is stopped, when the idle
//! turn is stopped, or when the bot stops. The asker reads the work by its
//! line's link, which holds no control, and the operator acts on it through
//! the bot's reference.
use super::{
	captp::{World, action},
	captp_direct::{clear_outputs, output, turn},
	feed::transcript_links,
	rig::{Bot, eventually},
	session_rig::{attach, host, run_within},
};
use glowcap::PendingWork;
use rooms_application::{
	agents::bot::{self as reference, Bot as Reference},
	live::{
		following::{ChildStamp, Wanted},
		terminal::{self, Terminal},
		transcript::{self, Body, Content, Ending, Progress, Transcript},
	},
	word::Word,
};
use rooms_glowcap::client::workspace::{EffectStatus, Follow};
use rooms_platform::HostPlatform;
use rooms_services::session::attached::View;
use serde_json::{Value, json};
use std::time::Duration;

/// Serve with the permission a background command needs.
fn serve_full(world: &World) -> Bot {
	world
		.rig
		.serve_linked(&world.fixture.peers[0].link, json!({"permission": ["full"]}))
}

/// The bot's operator reference, followed by the link the bot keeps in its
/// directory so the session reaches what it lists, and the way to the bot's
/// first open turn under it. The link is never printed, and the follow lasts
/// until its holder releases it.
pub(super) async fn operated(view: &View<HostPlatform>, world: &World) -> (Follow<HostPlatform>, Wanted, ChildStamp) {
	let link = std::fs::read_to_string(world.rig.dir.join("operator.link")).expect("the bot keeps its operator's link");
	let wanted = Wanted::new(reference::KIND, link.trim(), "whole").unwrap();
	let hold = view.live_following(&wanted).await.unwrap();
	let (turn, selected) = loop {
		let Some(read) = hold.read().await.unwrap() else {
			continue;
		};
		let Some(copy) = read.copy else { continue };
		let shown = serde_json::from_slice::<Reference>(&copy.state).unwrap();
		if let Some(turn) = shown.turns().first() {
			break (turn.reference, read.children.unwrap());
		}
	};
	let turn = wanted.clone().under(turn, transcript::KIND).unwrap();
	(hold, turn, selected)
}

/// How many lines of the direct conversation hold no words: a command's
/// line, which links its terminal and is never given any.
fn wordless(world: &World) -> usize {
	let seen = world.seen();
	seen.iter()
		.filter(|line| line.kind == "direct" && line.line.is_some() && line.text.is_empty())
		.count()
}

fn answers(world: &World) -> usize {
	world.count_starting("direct", "exit=")
}

/// The other member asks the bot privately for one turn of actions, and the
/// bot's answer there, one exit per action, once it arrives.
fn direct(world: &World, actions: &[Value]) -> String {
	let before = answers(world);
	clear_outputs(world);
	world.dm(&format!("act:{}", Value::Array(actions.to_vec())));
	eventually("the turn's answer in the direct conversation", || {
		let seen = world.seen();
		let mut said = seen
			.iter()
			.filter(|line| line.kind == "direct" && line.text.starts_with("exit="));
		said.nth(before).map(|line| line.text.clone())
	})
}

fn background(id: &str, command: &str) -> Value {
	action("background", json!({"id": [id], "command": [command]}), &[])
}

/// What `backgrounds --id` answers for the command, asked in a turn.
fn read(world: &World, id: &str) -> Value {
	assert_eq!(
		direct(world, &[action("backgrounds", json!({"id": [id]}), &[])]),
		"exit=0"
	);
	output(world, 0)["background"].clone()
}

#[test]
fn a_background_command_outlives_its_turn_and_its_agent_reads_and_stops_it() {
	let world = World::new("bot-background");
	let bot = serve_full(&world);
	let start = background("watch", "echo ready; sleep 300");
	// Asking twice in one turn starts one command.
	assert_eq!(direct(&world, &[start.clone(), start]), "exit=0 exit=0");
	let started = output(&world, 0)["background"].clone();
	assert_eq!(started["state"], "running", "{started}");
	assert_eq!(output(&world, 1)["background"]["id"], "watch");
	// The command opens under the turn's transcript, so it posts no line.
	assert_eq!(wordless(&world), 0, "{}", world.rig.log());
	eventually("the command's output to reach its agent", || {
		(read(&world, "watch")["output"] == "ready").then_some(())
	});
	// A turn in the room is another conversation: it sees no command here.
	let stop = action("stop-background", json!({"id": ["watch"]}), &[]);
	assert_eq!(
		turn(&world, &[action("backgrounds", json!({}), &[]), stop.clone()]),
		"exit=0 exit=1"
	);
	assert_eq!(output(&world, 0)["backgrounds"], json!([]));
	assert_eq!(direct(&world, &[stop]), "exit=0");
	eventually("the command to end as stopped", || {
		(read(&world, "watch")["state"] == "stopped").then_some(())
	});
	assert_eq!(read(&world, "watch")["output"], "ready");
	assert_eq!(wordless(&world), 0);
	world.stopped(bot);
	world.finish();
}

/// A terminal that takes a while to host still opens under the transcript of
/// the turn that asked it, because the turn waits for it before it ends.
#[test]
fn a_command_whose_terminal_hosts_slowly_still_opens_under_its_turn() {
	let world = World::new("bot-background-slow");
	let bot = world.rig.serve_linked_at(
		&world.fixture.peers[0].link,
		json!({"permission": ["full"]}),
		Some("slow-command"),
	);
	assert_eq!(
		direct(&world, &[background("watch", "echo ready; sleep 300")]),
		"exit=0"
	);
	assert_eq!(output(&world, 0)["background"]["state"], "running");
	eventually("the command's output to reach its agent", || {
		(read(&world, "watch")["output"] == "ready").then_some(())
	});
	assert_eq!(wordless(&world), 0, "{}", world.rig.log());
	assert_eq!(
		direct(&world, &[action("stop-background", json!({"id": ["watch"]}), &[])]),
		"exit=0"
	);
	world.stopped(bot);
	world.finish();
}

/// The asker follows the turn's transcript after the turn ended, opens the
/// command from its entry, and reads what it printed, with no control. The
/// bot shares its work in full, so the asker reads the output too. The
/// operator types into the command and stops it by the terminal's control.
#[test]
fn a_command_opens_under_its_idle_turns_transcript_where_its_asker_reads_it_and_the_operator_types_into_it() {
	let world = World::new("bot-background-under");
	run_within(Duration::from_secs(90), async {
		let bot = world.rig.serve_linked(
			&world.fixture.peers[0].link,
			json!({"permission": ["full"], "watch-detail": ["full"]}),
		);
		assert_eq!(direct(&world, &[background("watch", "echo ready; cat")]), "exit=0");
		let link = eventually("the agent line with its link", || transcript_links(&world).pop());
		let page = host().await;
		let view = attach(&page, &world.fixture.peers[1].link).await;
		let wanted = Wanted::new(transcript::KIND, &link, "whole").unwrap();
		let hold = view.live_following(&wanted).await.unwrap();
		let (entry, parent) = loop {
			let Some(read) = hold.read().await.unwrap() else {
				continue;
			};
			let Some(copy) = read.copy else { continue };
			let shown = serde_json::from_slice::<Transcript>(&copy.state).unwrap();
			let linked = shown.entries().iter().find_map(|entry| match &entry.content {
				Content::Body(Body::Child(linked)) => Some((entry.title.clone(), linked.clone())),
				_ => None,
			});
			// The turn answered, and the command it left running keeps its
			// transcript open, as idle.
			if let Some(linked) = linked
				&& shown.head().progress == Progress::Idle
			{
				assert!(shown.head().stop.is_none(), "the asker's share shows the stop");
				break (linked, read.children.unwrap());
			}
		};
		let (title, linked) = entry;
		assert_eq!((title.as_str(), linked.kind.as_str()), ("watch", terminal::KIND));
		let read_by = |wanted: &Wanted| wanted.clone().under(linked.reference, terminal::KIND).unwrap();
		let reading = view.live_child(&read_by(&wanted), parent, false).await.unwrap();
		let shown = loop {
			let copy = reading.read().await.unwrap().and_then(|read| read.copy);
			let Some(copy) = copy else { continue };
			let shown = serde_json::from_slice::<Terminal>(&copy.state).unwrap();
			if shown.bytes().starts_with(b"ready") {
				break shown;
			}
		};
		assert_eq!(
			(shown.title(), shown.command()),
			("watch", "echo ready; cat"),
			"a command is titled by the name its agent gave it"
		);
		assert!(
			shown.control().is_none(),
			"the asker's share shows the terminal's control"
		);
		reading.release().await.unwrap();
		let (operator, operating, selected) = operated(&view, &world).await;
		let operated_turn = view.live_child(&operating, selected, false).await.unwrap();
		// The session reaches the command only once its copy of the turn
		// links it.
		let parent = loop {
			let Some(read) = operated_turn.read().await.unwrap() else {
				continue;
			};
			let Some(copy) = read.copy else { continue };
			let shown = serde_json::from_slice::<Transcript>(&copy.state).unwrap();
			if shown
				.entries()
				.iter()
				.any(|entry| entry.content == Content::Body(Body::Child(linked.clone())))
			{
				break read.children.unwrap();
			}
		};
		let command = view.live_child(&read_by(&operating), parent, true).await.unwrap();
		let (control, stamp) = loop {
			let Some(read) = command.read().await.unwrap() else {
				continue;
			};
			let Some(copy) = read.copy else { continue };
			let shown = serde_json::from_slice::<Terminal>(&copy.state).unwrap();
			if let Some(control) = shown.control() {
				break (control.reference, read.current.unwrap());
			}
		};
		let typed = command
			.call(stamp, control, Word::new(terminal::INPUT).unwrap(), b"hello\r")
			.await
			.unwrap();
		assert!(typed.is_empty(), "{typed:?}");
		// The terminal echoes the line as it is typed, and the command prints
		// it back once Enter ends it.
		loop {
			let copy = command.read().await.unwrap().and_then(|read| read.copy);
			let Some(copy) = copy else { continue };
			let shown = serde_json::from_slice::<Terminal>(&copy.state).unwrap();
			if shown.bytes().ends_with(b"hello\r\nhello\r\n") {
				break;
			}
		}
		let stop = control;
		let answer = command
			.call(stamp, stop, Word::new(terminal::STOP).unwrap(), b"")
			.await
			.unwrap();
		assert!(answer.is_empty(), "{answer:?}");
		eventually("the command to end as stopped", || {
			(read(&world, "watch")["state"] == "stopped").then_some(())
		});
		// Its last command ended, so the turn closes as it ended: done.
		loop {
			let copy = hold.read().await.unwrap().and_then(|read| read.copy);
			let Some(copy) = copy else { continue };
			let shown = serde_json::from_slice::<Transcript>(&copy.state).unwrap();
			if shown.head().progress != Progress::Idle {
				assert_eq!(shown.head().progress, Progress::Closed(Ending::Done));
				break;
			}
		}
		command.release().await.unwrap();
		operated_turn.release().await.unwrap();
		operator.release().await.unwrap();
		hold.release().await.unwrap();
		drop(view);
		page.close(PendingWork::Cancel).await.unwrap();
		assert_eq!(wordless(&world), 0);
		world.stopped(bot);
	});
	world.finish();
}

/// The operator stops an idle turn by its stop, which stops every command
/// the turn left running, and the turn closes as stopped.
#[test]
fn an_idle_turns_stop_stops_every_command_it_left_running() {
	let world = World::new("bot-background-idle-stop");
	run_within(Duration::from_secs(90), async {
		let bot = serve_full(&world);
		let commands = [background("one", "sleep 300"), background("two", "sleep 300")];
		assert_eq!(direct(&world, &commands), "exit=0 exit=0");
		eventually("the agent line with its link", || transcript_links(&world).pop());
		let page = host().await;
		let view = attach(&page, &world.fixture.peers[1].link).await;
		let (operator, operating, selected) = operated(&view, &world).await;
		let turn = view.live_child(&operating, selected, true).await.unwrap();
		let (stop, stamp) = loop {
			let Some(read) = turn.read().await.unwrap() else {
				continue;
			};
			let Some(copy) = read.copy else { continue };
			let shown = serde_json::from_slice::<Transcript>(&copy.state).unwrap();
			let linked = shown
				.entries()
				.iter()
				.filter(|entry| matches!(entry.content, Content::Body(Body::Child(_))))
				.count();
			if linked == 2 && shown.head().progress == Progress::Idle {
				let stop = shown.head().stop.as_ref().expect("the idle turn holds its stop");
				break (stop.reference, read.current.unwrap());
			}
		};
		let answer = turn
			.call(stamp, stop, Word::new(transcript::STOP).unwrap(), b"")
			.await
			.unwrap();
		assert!(answer.is_empty(), "{answer:?}");
		for id in ["one", "two"] {
			eventually("each command to end as stopped", || {
				(read(&world, id)["state"] == "stopped").then_some(())
			});
		}
		loop {
			let copy = turn.read().await.unwrap().and_then(|read| read.copy);
			let Some(copy) = copy else { continue };
			let shown = serde_json::from_slice::<Transcript>(&copy.state).unwrap();
			if shown.head().progress != Progress::Idle {
				assert_eq!(shown.head().progress, Progress::Closed(Ending::Stopped));
				break;
			}
		}
		turn.release().await.unwrap();
		operator.release().await.unwrap();
		drop(view);
		page.close(PendingWork::Cancel).await.unwrap();
		world.stopped(bot);
	});
	world.finish();
}

/// A stop whose ledger write fails is refused before it asks any command to
/// stop, so the turn's commands keep running and the reader may try again.
#[test]
fn a_stop_that_cannot_be_saved_leaves_the_turns_commands_running() {
	let world = World::new("bot-background-stop-unsaved");
	run_within(Duration::from_secs(90), async {
		let bot = world.rig.serve_linked_at(
			&world.fixture.peers[0].link,
			json!({"permission": ["full"]}),
			Some("stop-write"),
		);
		let held = json!({"after": "go"});
		world.dm(&format!("act:{}", json!([background("watch", "sleep 300"), held])));
		let table = world.rig.dir.join("background/commands.json");
		let state = || -> Value {
			let table: Value = serde_json::from_slice(&std::fs::read(&table).unwrap_or_default()).unwrap_or_default();
			table["rows"][0]["state"].clone()
		};
		eventually("the command to run", || {
			(state()["running"] != Value::Null).then_some(())
		});
		let page = host().await;
		let view = attach(&page, &world.fixture.peers[1].link).await;
		let (operator, operating, selected) = operated(&view, &world).await;
		let turn = view.live_child(&operating, selected, true).await.unwrap();
		let (stop, stamp) = loop {
			let copy = turn.read().await.unwrap().and_then(|read| read.copy.zip(read.current));
			let Some((copy, current)) = copy else { continue };
			let shown = serde_json::from_slice::<Transcript>(&copy.state).unwrap();
			if let Some(stop) = shown.head().stop.as_ref() {
				break (stop.reference, current);
			}
		};
		let answer = turn.call(stamp, stop, Word::new(transcript::STOP).unwrap(), b"").await;
		assert!(format!("{answer:?}").contains("could not be stopped"), "{answer:?}");
		assert_eq!(state(), json!({"running": {"stop": false}}));
		let workdir = eventually("the action's output", || {
			let mut dirs = std::fs::read_dir(world.rig.dir.join("work")).ok()?;
			dirs.find_map(|entry| Some(entry.ok()?.path()).filter(|dir| dir.join("act-0.out").exists()))
		});
		std::fs::write(workdir.join("go"), "").unwrap();
		turn.release().await.unwrap();
		operator.release().await.unwrap();
		drop(view);
		page.close(PendingWork::Cancel).await.unwrap();
		world.stopped(bot);
	});
	world.finish();
}

#[test]
fn the_askers_stop_act_stops_an_idle_turns_background_work() {
	let world = World::new("bot-background-asker-stop");
	run_within(Duration::from_secs(90), async {
		let bot = serve_full(&world);
		assert_eq!(direct(&world, &[background("watch", "sleep 300")]), "exit=0");
		let link = eventually("the agent line with its link", || transcript_links(&world).pop());
		let page = host().await;
		let view = attach(&page, &world.fixture.peers[1].link).await;
		let wanted = Wanted::new(transcript::KIND, &link, "whole").unwrap();
		let hold = view.live_following(&wanted).await.unwrap();
		loop {
			let Some(copy) = hold.read().await.unwrap().and_then(|read| read.copy) else {
				continue;
			};
			let shown = serde_json::from_slice::<Transcript>(&copy.state).unwrap();
			if shown.head().progress == Progress::Idle {
				assert!(shown.head().stop.is_none());
				break;
			}
		}
		let args = [
			world.direct(),
			String::new(),
			"[]".into(),
			String::new(),
			json!([link, "stop", ""]).to_string(),
			String::new(),
		];
		let sent = view
			.command("asker-stops-idle-turn", view.revision().await.unwrap(), "say", &args)
			.await
			.unwrap();
		assert_eq!(sent, EffectStatus::Committed);
		loop {
			let Some(copy) = hold.read().await.unwrap().and_then(|read| read.copy) else {
				continue;
			};
			let shown = serde_json::from_slice::<Transcript>(&copy.state).unwrap();
			if shown.head().progress != Progress::Idle {
				assert_eq!(shown.head().progress, Progress::Closed(Ending::Stopped));
				break;
			}
		}
		eventually("the command to stop", || {
			(read(&world, "watch")["state"] == "stopped").then_some(())
		});
		hold.release().await.unwrap();
		drop(view);
		page.close(PendingWork::Cancel).await.unwrap();
		world.stopped(bot);
	});
	world.finish();
}

/// A turn that shows no transcript gives its command a line of its own.
#[test]
fn a_turn_with_no_transcript_gives_its_command_a_line_of_its_own() {
	let world = World::new("bot-background-line");
	let bot = world.rig.serve_linked_at(
		&world.fixture.peers[0].link,
		json!({"permission": ["full"]}),
		Some("agent-line-write"),
	);
	assert_eq!(direct(&world, &[background("watch", "sleep 300")]), "exit=0");
	assert_eq!(output(&world, 0)["background"]["state"], "running");
	assert_eq!(wordless(&world), 1, "{}", world.rig.log());
	world.stopped(bot);
	world.finish();
}

#[test]
fn a_background_command_ends_with_the_bot_and_reads_as_lost_after() {
	let world = World::new("bot-background-lost");
	let bot = serve_full(&world);
	assert_eq!(direct(&world, &[background("held", "echo $$; sleep 300")]), "exit=0");
	let shell = eventually("the command to print its process", || {
		read(&world, "held")["output"].as_str()?.parse::<u32>().ok()
	});
	assert!(std::path::Path::new(&format!("/proc/{shell}")).exists());
	world.stopped(bot);
	eventually("the command to end with the bot", || {
		(!std::path::Path::new(&format!("/proc/{shell}")).exists()).then_some(())
	});
	let bot = serve_full(&world);
	let held = read(&world, "held");
	assert_eq!(held["state"], "lost", "{held}");
	// Its id is free again, and a command that ends by itself says how.
	assert_eq!(direct(&world, &[background("held", "echo again; exit 7")]), "exit=0");
	let ended = eventually("the second command to exit", || {
		let held = read(&world, "held");
		(held["state"] == "exited").then_some(held)
	});
	assert_eq!(ended["code"], 7, "{ended}");
	assert_eq!(ended["output"], "again");
	world.stopped(bot);
	world.finish();
}

#[test]
fn a_bot_without_full_permission_starts_no_background_command() {
	let world = World::new("bot-background-safe");
	let bot = world.serve();
	let actions = [background("watch", "sleep 300"), action("backgrounds", json!({}), &[])];
	assert_eq!(direct(&world, &actions), "exit=1 exit=0");
	let refused = output(&world, 0).to_string();
	assert!(refused.contains("full permission"), "{refused}");
	assert_eq!(output(&world, 1)["backgrounds"], json!([]));
	assert_eq!(wordless(&world), 0);
	world.stopped(bot);
	world.finish();
}
