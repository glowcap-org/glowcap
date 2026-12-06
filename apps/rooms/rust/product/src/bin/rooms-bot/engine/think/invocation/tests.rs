use super::*;
use crate::bot::{
	classify::{Seq, Trigger},
	rooms::{Attachment, Cursor, Kind},
};

/// A run whose wait to clear its inbox outlasts the fetches' time limit,
/// held by a write that did not end when told, ends as a run out of time
/// before the harness starts.
#[tokio::test(start_paused = true)]
async fn a_run_that_cannot_clear_its_inbox_in_time_ends_before_the_harness() {
	let parts = super::super::super::fixture::parts("bot-invocation-unclear");
	let env = parts.env();
	let asked = Asked {
		conversation: ConversationId::new("c1"),
		kind: Kind::Room,
		triggers: vec![Trigger {
			thread: Default::default(),
			opening_until: None,
			scope: None,
			seq: Seq(1),
			event: Cursor::new("e1").unwrap(),
			line: "l1".into(),
			said: None,
			from: None,
			text: "look".into(),
			files: vec![Attachment {
				token: "t".into(),
				index: 0,
				name: "a.png".into(),
				mime: "image/png".into(),
				size: 1,
				width: 0,
				height: 0,
			}],
		}],
	};
	let id = env.ledger.borrow_mut().begin(&parts.store, asked.clone()).unwrap();
	env.ledger.borrow_mut().start_run(&parts.store, id, 0).unwrap();
	let lock = parts.store.inbox(id);
	let _writing = lock.read().await;
	let (_stop, mut stop) = watch::channel(false);
	let ends = Instant::now() + Duration::from_secs(60);
	let before = Runs {
		spent: 0,
		progress: Progress::Ready,
	};
	let run = attempt(&env, id, &asked, (1, before), ends, &mut stop).await.unwrap();
	let log = std::fs::read_to_string(parts.store.root().join("bot.log")).unwrap_or_default();
	assert!(!log.contains("the agent starts with"), "the harness started: {log}");
	let Run::GiveUp(cause) = run else {
		panic!("the run went on past the wait to clear its inbox");
	};
	let late = format!("the agent did not finish within {} seconds", env.config.deadline_secs);
	assert_eq!(cause.room, late);
}
