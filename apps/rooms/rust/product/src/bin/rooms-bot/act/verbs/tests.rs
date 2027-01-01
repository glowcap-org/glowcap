//! `send` opens only regular files beneath the turn's working directory,
//! reached without following a link.
use super::*;
use crate::{act::Budget, ledger::TurnId, rooms::ConversationId};
use rooms_application::room::place::{Place, ThreadWord};
use rooms_testing::scratch::Scratch;

fn turn(bot: &Path, conversation: &str, id: TurnId, place: Place) -> Turn {
	Turn {
		bot: bot.into(),
		conversation: conversation.into(),
		id,
		place: crate::rooms::Spot(place),
		workdir: None,
		shared_route: None,
		private_scope: None,
		by_tool: false,
		budget: Budget::starting(None),
	}
}

/// A direct message has no room thread, so its session refuses one.
#[test]
fn a_turn_in_a_thread_posts_elsewhere_outside_it() {
	let thread = Place::In(ThreadWord::from_bits(7));
	let turn = turn(Path::new("bot"), "room", TurnId(1), thread);
	assert_eq!(turn.place_in("room"), thread);
	assert_eq!(turn.place_in("direct"), Place::Main);
}

#[test]
fn send_opens_only_regular_files_beneath_the_work_directories_without_links() {
	let scratch = Scratch::create("bot-send-confined");
	let work = scratch.join("work");
	std::fs::create_dir_all(work.join("one/inbox")).unwrap();
	std::fs::write(work.join("one/inbox/kept.txt"), "kept").unwrap();
	std::fs::write(scratch.join("session.link"), "secret").unwrap();
	std::os::unix::fs::symlink(scratch.join("session.link"), work.join("one/link.txt")).unwrap();
	std::os::unix::fs::symlink(&*scratch, work.join("one/up")).unwrap();
	assert!(confined(&work, &work.join("one/inbox/kept.txt")).is_ok());
	assert!(confined(&work, &work.join("one/./inbox/kept.txt")).is_ok());
	for refused in [
		scratch.join("session.link"),
		work.join("one/link.txt"),
		work.join("one/up/session.link"),
		work.join("one/../../session.link"),
		work.join("one/inbox"),
		work.clone(),
	] {
		assert!(confined(&work, &refused).is_err(), "{}", refused.display());
	}
}

/// A shell command runs in the agent's own directory, so a relative path
/// resolves there. A tool's server starts where its client chose, so a tool
/// resolves in the turn's working directory.
#[test]
fn a_relative_path_resolves_in_the_directory_its_route_names() {
	use super::super::{Budget, Turn};
	let base = |by_tool| {
		Turn {
			place: Default::default(),
			workdir: Some("/the/turns/directory".into()),
			shared_route: None,
			private_scope: None,
			by_tool,
			bot: "unused".into(),
			conversation: "c".into(),
			id: crate::ledger::TurnId(1),
			budget: Budget::starting(None),
		}
		.base_directory()
		.unwrap()
	};
	assert_eq!(base(true), Path::new("/the/turns/directory"));
	assert_eq!(base(false), std::env::current_dir().unwrap());
}

/// A turn with no more time than the send reserve and the settle tail leaves
/// a verb no room for its first step, so the verb refuses before it takes a
/// place or sends anything, and a turn with room for a step does not.
#[test]
fn a_verb_with_no_room_for_a_step_before_its_tail_refuses_at_the_start() {
	use super::super::{
		Budget, Turn,
		time_budget::{SEND_RESERVE_MS, SETTLE_TAIL_MS},
	};
	use std::time::{Duration, SystemTime};
	let turn_ending = |left_ms: u64| Turn {
		place: Default::default(),
		workdir: None,
		shared_route: None,
		private_scope: None,
		by_tool: false,
		bot: "unused".into(),
		conversation: "c".into(),
		id: crate::ledger::TurnId(1),
		budget: Budget::starting(Some(SystemTime::now() + Duration::from_millis(left_ms))),
	};
	for left_ms in [
		0,
		SEND_RESERVE_MS / 2,
		SEND_RESERVE_MS,
		SEND_RESERVE_MS + SETTLE_TAIL_MS - 1_000,
	] {
		let refused = turn_ending(left_ms)
			.begin()
			.expect_err("no room for a step before the tail");
		let text = refused.to_string();
		assert!(
			text.contains("nothing was sent and no place was taken"),
			"{left_ms}: {text}"
		);
	}
	assert!(turn_ending(SEND_RESERVE_MS + SETTLE_TAIL_MS + 5_000).begin().is_ok());
	assert!(
		Turn {
			private_scope: None,
			budget: Budget::starting(None),
			..turn_ending(0)
		}
		.begin()
		.is_ok()
	);
}

#[test]
fn a_saved_stop_closes_admission_before_the_harness_and_budget_close() {
	use crate::{
		act::action_limit,
		checkpoints,
		classify::{Seq, Trigger},
		ledger::{Asked, Ledger},
		rooms::{Cursor, Kind},
		store::Store,
	};

	let root = Scratch::create("bot-stop-admission");
	let store = Store::open(&root).unwrap();
	let mut ledger = Ledger::start(&store, Cursor::start()).unwrap();
	let conversation = ConversationId::new("room");
	let id = ledger
		.begin(
			&store,
			Asked {
				conversation: conversation.clone(),
				kind: Kind::Room,
				triggers: vec![Trigger {
					opening_until: None,
					scope: None,
					seq: Seq(1),
					event: Cursor::new("1").unwrap(),
					line: "one".into(),
					said: None,
					from: None,
					text: "checkpoint the work".into(),
					files: vec![],
					thread: Default::default(),
				}],
			},
		)
		.unwrap();
	ledger.start_run(&store, id, 0).unwrap();
	action_limit::open(store.root(), &conversation, id).unwrap();
	let turn = turn(store.root(), conversation.as_str(), id, Place::Main);
	let run = |named: Value| {
		let body = json!({"verb": "task-checkpoint", "state": "", "arguments": [], "named": named});
		let request = Request::parse(&body.to_string()).unwrap();
		checkpoints::run(store.root(), id, &request, |_| {
			turn.require_running()?;
			Ok("a".repeat(64))
		})
	};
	let created = run(json!({"label": ["Job"], "text": ["before Stop"]})).unwrap();
	turn.spend().unwrap();
	let checkpoint = store.root().join("task-checkpoints/handles.json");
	let saved = std::fs::read(&checkpoint).unwrap();

	assert!(ledger.call_off(&store, id).unwrap());
	let update = json!({"handle": [created["handle"]], "revision": ["1"], "text": ["after Stop"]});
	let called_off = |outcome: Result<_, Error>| {
		let Err(Error::Declined(declined)) = outcome else {
			panic!("the stopped turn admitted another action");
		};
		assert_eq!(declined, crate::Declined::CalledOff);
		assert_eq!(
			declined.words(),
			"The reader stopped this turn, so it can act no further."
		);
	};
	called_off(run(update).map(drop));
	called_off(turn.spend());
	called_off(turn.require_running());
	assert_eq!(std::fs::read(checkpoint).unwrap(), saved);
	assert!(
		action_limit::spend(store.root(), &conversation, id).is_ok(),
		"the old budget is still open"
	);
}

/// A budget whose client can curtail its wait, and the curtail that does it.
fn curtailable() -> (super::super::Curtail, super::super::Budget) {
	use super::super::{Budget, curtailing};
	let (curtail, curtailed) = curtailing();
	(curtail, Budget::starting(None).curtailed_by(curtailed))
}

#[tokio::test(start_paused = true)]
async fn a_curtailed_budget_stops_every_step_before_the_look() {
	use super::super::Step;
	use std::{cell::Cell, time::Duration};
	use tokio::time::{Instant, sleep};
	for step in [Step::Attach, Step::Open, Step::Call] {
		let (curtail, budget) = curtailable();
		curtail.now();
		let polled = Cell::new(false);
		let stopped = budget
			.within(step, async {
				polled.set(true);
				std::future::pending::<()>().await;
			})
			.await;
		assert!(
			stopped.is_none() && !polled.get(),
			"{step:?} curtailed before it started"
		);
		assert_eq!(budget.main_ms(), 0);

		let (curtail, budget) = curtailable();
		let begun = Instant::now();
		let (stopped, ()) = tokio::join!(budget.within(step, std::future::pending::<()>()), async {
			sleep(Duration::from_secs(1)).await;
			curtail.now();
		});
		assert!(stopped.is_none(), "{step:?} curtailed during the step");
		assert_eq!(begun.elapsed(), Duration::from_secs(1));
	}
	let (_, budget) = curtailable();
	assert!(budget.main_ms() > 0, "an uncurtailed budget keeps its main time");
}

#[tokio::test(start_paused = true)]
async fn a_curtailed_look_still_answers_and_a_stuck_one_ends_within_the_settle_tail() {
	use super::super::{Step, time_budget::SETTLE_TAIL_MS};
	use std::time::Duration;
	use tokio::time::{Instant, sleep};
	let (curtail, budget) = curtailable();
	curtail.now();
	assert_eq!(budget.within(Step::Look, async { 7 }).await, Some(7));
	assert_eq!(budget.until_spent(async { 8 }).await, Some(8));

	let (curtail, budget) = curtailable();
	let begun = Instant::now();
	let tail = Duration::from_millis(SETTLE_TAIL_MS);
	let (stuck, ()) = tokio::join!(budget.within(Step::Look, std::future::pending::<()>()), async {
		sleep(Duration::from_secs(1)).await;
		curtail.now();
	});
	assert!(stuck.is_none());
	assert_eq!(begun.elapsed(), Duration::from_secs(1) + tail);

	let (curtail, budget) = curtailable();
	let begun = Instant::now();
	curtail.now();
	curtail.now();
	assert!(budget.until_spent(std::future::pending::<()>()).await.is_none());
	assert_eq!(begun.elapsed(), tail, "a second curtail does not move the look's end");
}

#[test]
fn a_look_ends_at_the_budget_or_the_settle_tail_after_a_curtail_whichever_is_first() {
	use super::super::time_budget::{SETTLE_TAIL_MS, look_end};
	use std::time::Duration;
	use tokio::time::Instant;
	let now = Instant::now();
	let end = now + Duration::from_secs(100);
	let tail = Duration::from_millis(SETTLE_TAIL_MS);
	assert_eq!(look_end(end, None), end);
	assert_eq!(look_end(end, Some(now)), now + tail);
	assert_eq!(look_end(end, Some(end - Duration::from_secs(1))), end);
}
