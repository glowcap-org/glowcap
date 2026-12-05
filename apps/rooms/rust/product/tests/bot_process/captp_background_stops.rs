//! A reader's stop of a turn whose commands run, on a real Rooms session,
//! when a write it takes fails. The ledger's save of a running turn's stop
//! commits it: a stop it could not save changes nothing, and a saved stop
//! whose commands could not be asked is answered and asked again by the
//! stopped turn. An idle turn's stop commits only by its commands' ask.
use super::{
	captp::World,
	captp_background::{background, operated},
	rig::eventually,
	session_rig::{attach, host, run_within},
};
use glowcap::PendingWork;
use rooms_application::{
	live::transcript::{self, Progress, Transcript},
	word::Word,
};
use serde_json::{Value, json};
use std::time::Duration;

/// The state of the turn's first command in the commands table.
fn state(world: &World) -> Value {
	let table = std::fs::read(world.rig.dir.join("background/commands.json")).unwrap_or_default();
	serde_json::from_slice::<Value>(&table).unwrap_or_default()["rows"][0]["state"].clone()
}

/// Serve armed at `fault`, and start a turn whose command runs while the
/// turn waits for a `go` file, or ends idle when `idle`.
fn started(world: &World, fault: &str, idle: bool) -> super::rig::Bot {
	let bot = world.rig.serve_linked_at(
		&world.fixture.peers[0].link,
		json!({"permission": ["full"]}),
		Some(fault),
	);
	let mut actions = vec![background("watch", "sleep 300")];
	if !idle {
		actions.push(json!({"after": "go"}));
	}
	world.dm(&format!("act:{}", json!(actions)));
	eventually("the command to run", || {
		(state(world)["running"] != Value::Null).then_some(())
	});
	bot
}

/// Attach as the operator, stop the bot's open turn once its transcript
/// reads `ready`, and give `check` each stop's answer, calling the same stop
/// again as many times as it asks.
async fn stopping(world: &World, ready: impl Fn(&Transcript) -> bool, mut check: impl FnMut(String) -> bool) {
	let page = host().await;
	let view = attach(&page, &world.fixture.peers[1].link).await;
	let (operator, operating, selected) = operated(&view, world).await;
	let turn = view.live_child(&operating, selected, true).await.unwrap();
	let (stop, stamp) = loop {
		let copy = turn.read().await.unwrap().and_then(|read| read.copy.zip(read.current));
		let Some((copy, current)) = copy else { continue };
		let shown = serde_json::from_slice::<Transcript>(&copy.state).unwrap();
		if let Some(stop) = shown.head().stop.as_ref().filter(|_| ready(&shown)) {
			break (stop.reference, current);
		}
	};
	loop {
		let answer = turn.call(stamp, stop, Word::new(transcript::STOP).unwrap(), b"").await;
		if !check(format!("{answer:?}")) {
			break;
		}
	}
	turn.release().await.unwrap();
	operator.release().await.unwrap();
	drop(view);
	page.close(PendingWork::Cancel).await.unwrap();
}

/// A stop whose ledger write fails is refused before it asks any command to
/// stop, so the turn's commands keep running and the reader may try again.
#[test]
fn a_stop_that_cannot_be_saved_leaves_the_turns_commands_running() {
	let world = World::new("bot-background-stop-unsaved");
	run_within(Duration::from_secs(90), async {
		let bot = started(&world, "stop-write", false);
		stopping(
			&world,
			|_| true,
			|answer| {
				assert!(answer.contains("could not be stopped"), "{answer}");
				false
			},
		)
		.await;
		assert_eq!(state(&world), json!({"running": {"stop": false}}));
		let workdir = eventually("the action's output", || {
			let mut dirs = std::fs::read_dir(world.rig.dir.join("work")).ok()?;
			dirs.find_map(|entry| Some(entry.ok()?.path()).filter(|dir| dir.join("act-0.out").exists()))
		});
		std::fs::write(workdir.join("go"), "").unwrap();
		world.stopped(bot);
	});
	world.finish();
}

/// A saved stop whose commands could not be asked is the reader's: the call
/// is answered, the turn ends stopped, and the stopped turn asks again.
#[test]
fn a_saved_stop_whose_commands_could_not_be_asked_stops_them_from_the_turn() {
	let world = World::new("bot-background-stop-owed");
	run_within(Duration::from_secs(90), async {
		let bot = started(&world, "stop-commands", false);
		stopping(
			&world,
			|_| true,
			|answer| {
				assert_eq!(answer, "Ok([])");
				false
			},
		)
		.await;
		eventually("the command to end as stopped", || {
			(state(&world)["ended"]["how"] == "stopped").then_some(())
		});
		eventually("the turn to end stopped", || {
			world.rig.log().contains("a reader stopped it").then_some(())
		});
		world.stopped(bot);
	});
	world.finish();
}

/// An idle turn's stop commits only by asking its commands, so a failed ask
/// changes nothing and the reader's next stop asks again.
#[test]
fn an_idle_turns_stop_whose_commands_could_not_be_asked_is_refused_and_asked_again() {
	let world = World::new("bot-background-idle-stop-refused");
	run_within(Duration::from_secs(90), async {
		let bot = started(&world, "stop-commands", true);
		let mut stops = 0;
		stopping(
			&world,
			|shown| shown.head().progress == Progress::Idle,
			|answer| {
				stops += 1;
				if stops == 1 {
					assert!(answer.contains("could not be stopped"), "{answer}");
					assert_eq!(state(&world), json!({"running": {"stop": false}}));
				} else {
					assert_eq!(answer, "Ok([])");
				}
				stops == 1
			},
		)
		.await;
		eventually("the command to end as stopped", || {
			(state(&world)["ended"]["how"] == "stopped").then_some(())
		});
		world.stopped(bot);
	});
	world.finish();
}
