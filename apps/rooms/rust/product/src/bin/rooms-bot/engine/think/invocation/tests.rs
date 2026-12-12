use super::*;
use crate::bot::{
	classify::{Seq, Trigger},
	config::SessionScope,
	rooms::{Attachment, Cursor, Kind},
};
use futures_util::FutureExt;

/// A stalled inbox neither occupies the shared provider nor starts its own
/// run when the attachment preparation deadline passes.
#[tokio::test(start_paused = true)]
async fn a_run_waiting_to_clear_its_inbox_leaves_the_shared_agent_available() {
	let mut parts = super::super::super::fixture::parts("bot-invocation-unclear");
	parts.config.session_scope = SessionScope::Bot;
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
	let mut attempting = std::pin::pin!(attempt(&env, id, &asked, (1, before), ends, &mut stop));
	assert!(
		attempting.as_mut().now_or_never().is_none(),
		"the inbox is still waiting"
	);
	assert!(
		env.shared_agent.try_lock().is_ok(),
		"another turn can take the provider"
	);
	let run = attempting.await.unwrap();
	let log = std::fs::read_to_string(parts.store.root().join("bot.log")).unwrap_or_default();
	assert!(!log.contains("the agent starts with"), "the harness started: {log}");
	let Run::GiveUp(cause) = run else {
		panic!("the run went on past the wait to clear its inbox");
	};
	let late = format!("the agent did not finish within {} seconds", env.config.deadline_secs);
	assert_eq!(cause.room, late);
}
