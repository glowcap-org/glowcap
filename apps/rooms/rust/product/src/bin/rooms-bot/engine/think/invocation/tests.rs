use super::*;
use crate::bot::{
	classify::{Seq, Trigger},
	config::SessionScope,
	rooms::{Attachment, Cursor, Kind},
};
use futures_util::FutureExt;

fn request() -> Asked {
	Asked {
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
	}
}

/// A stalled inbox neither occupies the shared provider nor starts its own
/// run when the attachment preparation deadline passes.
#[tokio::test(start_paused = true)]
async fn a_run_waiting_to_clear_its_inbox_leaves_the_shared_agent_available() {
	let mut parts = super::super::super::fixture::parts("bot-invocation-unclear");
	parts.config.session_scope = SessionScope::Bot;
	let env = parts.env();
	let asked = request();
	let id = env.ledger.borrow_mut().begin(&parts.store, asked.clone()).unwrap();
	env.ledger.borrow_mut().start_run(&parts.store, id, 0).unwrap();
	let _writing = crate::bot::inbox::hold(parts.store.root(), id).await.unwrap();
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
	assert_eq!(
		cause.room,
		"the bot could not prepare the attachment inbox in time. Send the message again"
	);
}

/// The provider becomes available on the same poll that a refusal is
/// visible. In particular a durable Stop must work even without a live
/// feed to signal the waiting task.
#[tokio::test(start_paused = true)]
async fn a_waiting_turn_rechecks_admission_at_unlock() {
	let mut parts = super::super::super::fixture::parts("bot-shared-admission");
	parts.config.session_scope = SessionScope::Bot;
	let env = parts.env();
	let asked = request();
	let origin = shown_threads::Origin {
		conversation: asked.conversation.clone(),
		kind: asked.kind,
		direct_scope: None,
	};
	let id = env.ledger.borrow_mut().begin(&parts.store, asked).unwrap();
	let (stop, mut shutdown) = watch::channel(false);
	for expire in [true, false] {
		let held = env.shared_agent.lock().await;
		let ends = Instant::now() + Duration::from_secs(1);
		let mut waiting = std::pin::pin!(session::acquire(&env, id, (&origin, "room"), ends, &mut shutdown));
		assert!(waiting.as_mut().now_or_never().is_none());
		if expire {
			tokio::time::advance(Duration::from_secs(1)).await;
		} else {
			assert!(env.ledger.borrow_mut().call_off(&parts.store, id).unwrap());
		}
		drop(held);
		match (expire, waiting.await) {
			(true, Err(Run::GiveUp(cause))) => assert!(cause.room.contains("still busy"), "{}", cause.room),
			(false, Err(Run::CalledOff)) => {}
			_ => panic!("a queued refusal was lost at unlock"),
		}
		assert!(env.shared_agent.try_lock().is_ok());
	}
	stop.send(true).unwrap();
	assert!(matches!(
		session::acquire(&env, id, (&origin, "room"), Instant::now(), &mut shutdown).await,
		Err(Run::NotStarted)
	));
}
