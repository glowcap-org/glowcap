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
	let _writing = crate::bot::inbox::tests::holding(&parts.store, id);
	let (_stop, mut stop) = watch::channel(false);
	let deadline = Deadline::starting(Duration::from_secs(60));
	let before = Runs {
		spent: 0,
		progress: Progress::Ready,
	};
	let mut attempting = std::pin::pin!(attempt(&env, id, &asked, (1, before), &deadline, &mut stop));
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
	// A turn queued behind a busy agent outlasts its own wait, and starts
	// with a whole wait once the agent is free.
	let wait = Duration::from_secs(1);
	let deadline = Deadline::starting(wait);
	let held = env.shared_agent.lock().await;
	{
		let mut waiting = std::pin::pin!(session::acquire(&env, id, (&origin, "room"), &deadline, &mut shutdown));
		assert!(waiting.as_mut().now_or_never().is_none());
		tokio::time::advance(wait * 5).await;
		assert!(waiting.as_mut().now_or_never().is_none(), "the queued turn expired");
		drop(held);
		drop(waiting.await.ok().expect("the queued turn was refused the free agent"));
	}
	assert_eq!(deadline.left(), wait);
	// A stop made while the turn waits ends it once the agent is free.
	let held = env.shared_agent.lock().await;
	{
		let mut waiting = std::pin::pin!(session::acquire(&env, id, (&origin, "room"), &deadline, &mut shutdown));
		assert!(waiting.as_mut().now_or_never().is_none());
		assert!(env.ledger.borrow_mut().call_off(&parts.store, id).unwrap());
		drop(held);
		assert!(
			matches!(waiting.await, Err(Run::CalledOff)),
			"a queued stop was lost at unlock"
		);
	}
	assert!(env.shared_agent.try_lock().is_ok());
	stop.send(true).unwrap();
	assert!(matches!(
		session::acquire(&env, id, (&origin, "room"), &deadline, &mut shutdown).await,
		Err(Run::NotStarted)
	));
}

/// When the conversation's waiting agent ends without taking the turn, the
/// prompt of the agent that replaces it is made after that end, so it can hold
/// a line that joined the turn meanwhile. The prompt here is the test's own,
/// which lists the lines the ledger holds as it is made.
#[tokio::test]
async fn the_agent_that_replaces_a_waiting_one_is_given_a_prompt_made_after_it_ended() {
	let parts = super::super::super::fixture::parts("bot-invocation-waiting-ended");
	let env = parts.env();
	let mut asked = request();
	asked.triggers[0].files.clear();
	asked.kind = Kind::Direct;
	let id = env.ledger.borrow_mut().begin(&parts.store, asked.clone()).unwrap();
	env.ledger.borrow_mut().start_run(&parts.store, id, 0).unwrap();
	let conversation = &asked.conversation;
	let waiting = env.threads.borrow_mut().park_silent("room", conversation.clone());
	let prompts = std::cell::RefCell::new(Vec::new());
	let prompt = |_| {
		let ledger = env.ledger.borrow();
		let texts: Vec<_> = ledger.held(id)?.iter().map(|line| line.text.clone()).collect();
		prompts.borrow_mut().push(texts);
		Ok(String::new())
	};
	let (groups, log) = (parts.store.groups().unwrap(), parts.store.logger());
	let origin = shown_threads::Origin {
		conversation: conversation.clone(),
		kind: asked.kind,
		direct_scope: None,
	};
	let here = parts.store.root();
	let deadline = Deadline::starting(Duration::from_secs(60));
	let inputs = Inputs {
		shared: false,
		route_stem: "room",
		scheduled: false,
		id,
		conversation,
		prompt: &prompt,
		system: "",
		place: Place {
			workdir: here,
			groups: &groups,
			whose: Whose::Conversation {
				id: conversation,
				stem: "room",
			},
			log: &log,
			chosen: &env.chosen,
		},
		sends: Default::default(),
		origin: &origin,
		state: here,
		home: here,
		inbox: None,
		files: &inbox::Outcomes::default(),
		deadline: &deadline,
	};
	let (stop, mut stopped) = watch::channel(false);
	let mut invoking = std::pin::pin!(invoke(&env, &inputs, None, &mut stopped));
	assert!(invoking.as_mut().now_or_never().is_none(), "the agent took the turn");
	let more = Trigger {
		seq: Seq(2),
		event: Cursor::new("e2").unwrap(),
		text: "and the tests".into(),
		..asked.triggers[0].clone()
	};
	let told = env
		.steers
		.tell(&mut env.ledger.borrow_mut(), &parts.store, conversation, &more);
	assert_eq!(told.unwrap(), crate::bot::engine::steer::Told::Yes);
	// The stop keeps the new agent from starting once its prompt is made.
	stop.send(true).unwrap();
	drop(waiting);
	assert!(matches!(invoking.await.unwrap().finish, Finish::Cancelled));
	assert_eq!(*prompts.borrow(), [vec!["look"], vec!["look", "and the tests"]]);
}
