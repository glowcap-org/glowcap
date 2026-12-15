//! When a feed's turn is called off and when its feed closes, without a
//! session.
use super::{
	answers::{Answers, NOT_OFFERED, REPLIES, REPLY_QUEUE_FULL, SETTLED},
	*,
};
use crate::bot::runner::{AnswerDelivery, RequestedAnswer};
use crate::bot::{config::Config, engine::Step as Next, error::Error, harness::Asking, record::Places};
use rooms_application::live::Controls;
use rooms_application::live::hosting::ObjectId;
use rooms_application::live::transcript::Reply;
use rooms_testing::scratch::Scratch;
use tokio::sync::{mpsc, oneshot};

/// A stop whose commands are asked to stop.
fn stops(_: TurnId) -> Result<(), &'static str> {
	Ok(())
}

#[cfg(feature = "test-support")]
mod finalization;

pub(super) fn feeding(root: &Scratch) -> Feed {
	let places = Places {
		workdir: "/work".into(),
		home: "/bot".into(),
		inbox: None,
	};
	Feed {
		inner: RefCell::new(Inner {
			record: Record::new("Turn", "claude", ("Say hi", None), places, Vec::new()).unwrap(),
			state: Lifecycle::Feeding { end: None },
			queue: VecDeque::new(),
			opened: Vec::new(),
		}),
		handle: Handle {
			connection: 0,
			object: ObjectId(1),
		},
		link: crate::bot::rooms::LineLink::new("transcript", "ocapn://abc.tcp-testing-only/s/one").unwrap(),
		id: TurnId(1),
		conversation: ConversationId::new("test-conversation"),
		kind: crate::bot::rooms::Kind::Direct,
		askers: Vec::new(),
		log: Log::in_directory(root),
		began: Instant::now(),
		news: Notify::new(),
		over: Cell::new(false),
		called_off: watch::channel(false).0,
		answers: Answers::new(true),
		direct: RefCell::default(),
		thread_write: Default::default(),
		publication: Default::default(),
	}
}

#[test]
fn an_answer_reaches_the_waiting_run_only_when_the_request_offers_it() {
	use crate::bot::harness::{Act, Ask};
	use rooms_application::live::transcript::{Answer, Body, Content};
	let root = Scratch::create("bot-feed-answer");
	let feed = feeding(&root);
	feed.step(Step::of(Act::Ask {
		key: "7".into(),
		ask: Ask {
			asking: Asking::Question,
			prompt: "Which?".into(),
			choices: vec!["One".into(), "Two".into()],
			free_text: false,
		},
	}));
	let control = {
		let inner = feed.inner.borrow();
		let entry = inner.record.transcript().entries().last().unwrap();
		match &entry.content {
			Content::Body(Body::Request(request)) => request.control.clone().unwrap().reference,
			other => panic!("not a request: {other:?}"),
		}
	};
	let pick = |choice| Answer {
		choice: Some(choice),
		text: String::new(),
	};
	assert_eq!(
		feed.answer(control, Reply::Answer(pick(1))).err(),
		Some(SETTLED),
		"nothing waits on it"
	);
	let (answering, mut replied) = feed.answers();
	assert!(answering.questions && !answering.approvals);
	assert_eq!(feed.answer(control, Reply::Answer(pick(2))).err(), Some(NOT_OFFERED));
	{
		let queue = feed.answers.replied.borrow();
		let sender = queue.as_ref().unwrap();
		for _ in 0..REPLIES {
			sender
				.try_send(RequestedAnswer {
					reply: ("other request".into(), None),
					accepted: oneshot::channel().0,
				})
				.ok()
				.unwrap();
		}
	}
	assert_eq!(
		feed.answer(control, Reply::Answer(pick(1))).err(),
		Some(REPLY_QUEUE_FULL)
	);
	for _ in 0..REPLIES {
		assert!(replied.try_recv().is_ok());
	}
	let mut receipt = feed.answer(control, Reply::Answer(pick(1))).unwrap();
	assert!(matches!(receipt.try_recv(), Err(oneshot::error::TryRecvError::Empty)));
	let request = replied.try_recv().unwrap();
	assert_eq!(request.reply, ("7".to_owned(), Some(pick(1))));
	request.accepted.send(AnswerDelivery::Sent).unwrap();
	assert_eq!(receipt.try_recv(), Ok(AnswerDelivery::Sent));
	assert_eq!(
		feed.answer(control, Reply::Decline).err(),
		Some(SETTLED),
		"a request takes one answer"
	);
	assert!(replied.try_recv().is_err());
	feed.step(Step::of(Act::Settled {
		key: "7".into(),
		answer: Some(pick(1)),
	}));
	assert_eq!(feed.answer(control, Reply::Decline).err(), Some(SETTLED));
}

#[test]
fn a_stopped_feed_closes_its_answer_route_after_draining_accepted_answers() {
	let root = Scratch::create("bot-feed-answer-route");
	let feed = feeding(&root);
	let (_, mut replied) = feed.answers();
	let (accepted, _receipt) = oneshot::channel();
	feed.answers
		.replied
		.borrow()
		.as_ref()
		.unwrap()
		.try_send(RequestedAnswer {
			reply: ("accepted".into(), None),
			accepted,
		})
		.ok()
		.unwrap();

	feed.stop("the host stopped taking transcript changes");
	assert_eq!(replied.try_recv().unwrap().reply.0, "accepted");
	assert!(matches!(
		replied.try_recv(),
		Err(mpsc::error::TryRecvError::Disconnected)
	));
	let (_, mut reopened) = feed.answers();
	assert!(matches!(
		reopened.try_recv(),
		Err(mpsc::error::TryRecvError::Disconnected)
	));
}

#[test]
fn operator_listing_never_adds_approval_authority_to_members() {
	use crate::bot::runner::OperatorListing;
	let root = Scratch::create("bot-feed-listed");
	let feed = feeding(&root);
	let (unlisted, _) = feed.answers();
	assert!(unlisted.questions && !unlisted.approvals, "{unlisted:?}");
	assert_eq!(feed.listing(), OperatorListing::Pending);
	feed.listed();
	let (listed, _) = feed.answers();
	assert_eq!(listed, unlisted);
	assert_eq!(feed.listing(), OperatorListing::Listed { restored: false });
}

#[cfg(feature = "test-support")]
#[tokio::test]
async fn a_failed_operator_mutation_restores_the_earlier_turn_after_withdrawal() {
	use crate::bot::{
		config::SessionScope,
		engine::{fixture, operator, shown_threads},
		runner::OperatorListing,
	};
	use futures_util::FutureExt as _;
	let mut parts = fixture::parts("bot-operator-restore");
	parts.config.session_scope = SessionScope::Bot;
	std::fs::write(parts.scratch.join("session/hosting"), "").unwrap();
	let env = parts.env();
	let mut first = feeding(&parts.scratch);
	let first_record = first.inner.borrow().record.transcript().clone();
	first.handle = env.rooms.open(&first_record, None).await.unwrap();
	let first = Rc::new(first);
	let mut other = feeding(&parts.scratch);
	other.id = TurnId(2);
	other.handle = env.rooms.open(&first_record, None).await.unwrap();
	env.feeds.borrow_mut().insert(first.id, Slot::Feed(first.clone()));
	assert!(operator::list(&env, first.id, &first).await);
	let original_link = std::fs::read(parts.store.root().join(operator::LINK)).unwrap();

	let change_faults = parts.scratch.join("session/bot-change-faults");
	std::fs::write(&change_faults, "unreachable\n").unwrap();
	std::fs::write(parts.scratch.join("session/withdraw-faults"), "unreachable\n").unwrap();
	assert!(!operator::list(&env, other.id, &other).await);
	assert_eq!(first.listing(), OperatorListing::Restoring);

	let mut listing = first.operator_listing();
	let (finished, ending) = oneshot::channel();
	let mut publishing = std::pin::pin!(operator::run(&env, async { ending.await.unwrap() }));
	env.operator.changed();
	assert!(publishing.as_mut().now_or_never().is_none());
	assert_eq!(first.listing(), OperatorListing::Restoring);
	tokio::time::timeout(Duration::from_secs(2), async {
		tokio::join!(
			publishing,
			shown_threads::run(&env, async {
				listing
					.wait_for(|state| matches!(state, OperatorListing::Listed { restored: true }))
					.await
					.unwrap();
				finished.send(()).unwrap();
			}),
		);
	})
	.await
	.unwrap();
	assert_eq!(
		std::fs::read(parts.store.root().join(operator::LINK)).unwrap(),
		original_link
	);

	assert!(operator::list(&env, other.id, &other).await);
	std::fs::write(change_faults, "unreachable\n").unwrap();
	operator::done(&env, other.id).await;
	assert_eq!(first.listing(), OperatorListing::Unavailable);
}

#[test]
fn a_turn_is_called_off_once_and_a_turn_whose_ending_is_known_refuses() {
	let root = Scratch::create("bot-feed-call-off");
	let feed = feeding(&root);
	let told = feed.called_off();
	assert_eq!(
		feed.call_off(|_| Err("the commands stayed")),
		Err("the commands stayed")
	);
	assert!(!*told.borrow(), "a stop whose commands refuse changes nothing");
	assert_eq!(feed.call_off(stops), Ok(()));
	assert!(*told.borrow(), "the run is told");
	assert_eq!(feed.call_off(stops), Ok(()), "called off already is called off still");
	let state = &feed.inner.borrow().state;
	assert!(matches!(
		state,
		Lifecycle::Feeding {
			end: Some(Ending::Stopped)
		}
	));
	let answering = feeding(&root);
	answering.answered();
	assert_eq!(answering.call_off(stops), Err(ENDED));
	assert!(!*answering.called_off().borrow(), "a refused call changes nothing");
}

#[test]
fn an_idle_turns_stop_asks_its_commands_to_stop_each_time_and_closes_it_stopped() {
	let root = Scratch::create("bot-feed-idle-stop");
	let feed = feeding(&root);
	feed.answered();
	{
		let inner = &mut *feed.inner.borrow_mut();
		inner.record.idle(0);
		inner.state = Lifecycle::Idle { end: None };
		assert!(inner.record.stops(STOP), "the idle turn holds its stop again");
	}
	let asked = Cell::new(0);
	let commands = |turn: TurnId| {
		assert_eq!(turn, TurnId(1));
		asked.set(asked.get() + 1);
		Ok(())
	};
	assert_eq!(feed.call_off(commands), Ok(()));
	assert_eq!(feed.call_off(commands), Ok(()));
	assert_eq!(asked.get(), 2, "a second stop asks again for what is left");
	assert!(!*feed.called_off().borrow(), "no run is told, because none runs");
	assert!(matches!(
		feed.inner.borrow().state,
		Lifecycle::Idle {
			end: Some(Ending::Stopped)
		}
	));
}

#[test]
fn a_turns_future_closes_its_feed_when_the_turn_is_over_and_only_then() {
	let failed = || Err(Error::Config("the turn failed".into()));
	assert!(ends_with(&Ok(Next::Finished), true));
	assert!(!ends_with(&Ok(Next::Stopped), true), "a stopped turn resumes");
	assert!(!ends_with(&Ok(Next::Deliver), true), "delivery follows");
	assert!(!ends_with(&failed(), true), "a failed stage is tried again");
	assert!(
		ends_with(&failed(), false),
		"a turn that left the ledger is never run again"
	);
}

#[test]
fn every_link_the_bot_posts_watches_at_the_watch_detail_and_holds_no_control() {
	use rooms_application::live::Detail;
	let config = Config {
		harness: "claude".into(),
		model: None,
		permission: crate::bot::harness::Permission::Safe,
		extensions: crate::bot::harness::Extensions::None,
		watch_detail: Detail::Full,
		deadline_secs: 60,
		glowcap: "/bin/true".into(),
		conversation_limit: 5,
		instructions: None,
		workdir: None,
		session_scope: Default::default(),
	};
	let posted = shown(&config);
	assert_eq!((posted.detail, posted.controls), (Detail::Full, Controls::none()));
}

/// A run that has ended leaves what is queued for the close, so its answer
/// does not wait for the backlog.
#[cfg(feature = "test-support")]
#[tokio::test]
async fn a_finished_run_leaves_the_backlog_for_the_close() {
	use crate::bot::{harness::Act, rooms::files::Files};
	let root = Scratch::create("bot-feed-backlog");
	let feed = feeding(&root);
	for _ in 0..3 {
		feed.step(Step::of(Act::Prose("a".into())));
	}
	let session = root.join("session");
	std::fs::create_dir_all(&session).unwrap();
	let files = Files::open(&session);
	feed.pump(&files, async {}).await;
	assert!(feed.feeding(), "the feed sent a change after the run ended");
	assert!(feed.next().is_some());
}

/// A feed whose transcript a stand-in session under `root` hosts, with the
/// stand-in and its directory.
#[cfg(feature = "test-support")]
pub(super) async fn hosted_feed(root: &Scratch) -> (Feed, crate::bot::rooms::files::Files, std::path::PathBuf) {
	use crate::bot::rooms::files::Files;
	let feed = feeding(root);
	let session = root.join("session");
	std::fs::create_dir_all(&session).unwrap();
	std::fs::write(session.join("hosting"), "").unwrap();
	let files = Files::open(&session);
	drop(feed.inner.borrow_mut().record.take());
	let share = crate::bot::rooms::Share {
		detail: rooms_application::live::Detail::Full,
		controls: Controls::none(),
	};
	let transcript = feed.inner.borrow().record.transcript().clone();
	let hosted = files.host(&transcript, &share).await.unwrap();
	assert!(feed.feeds(hosted.handle));
	(feed, files, session)
}

/// The transcript the stand-in at `session` holds as its first object.
#[cfg(feature = "test-support")]
pub(super) fn turns_transcript(session: &std::path::Path) -> Transcript {
	serde_json::from_slice(&std::fs::read(session.join("hosted-1.json")).unwrap()).unwrap()
}

/// A subagent the run handed a task to, whose transcript the close cannot
/// open, ends the turn's lost: no entry links it and no change reaches it.
#[cfg(feature = "test-support")]
#[tokio::test]
async fn a_subagent_that_cannot_open_in_the_close_ends_the_turn_lost() {
	use crate::bot::harness::{Act, Tool};
	let root = Scratch::create("bot-feed-close-open-fails");
	let (feed, files, session) = hosted_feed(&root).await;
	std::fs::write(session.join("open-under-faults"), "unreachable\n").unwrap();
	let task = Tool::Agent {
		name: Some("scout".into()),
		summary: Some("Find the loop".into()),
		task: "Find the retry loop.".into(),
	};
	feed.step(Step::of(Act::Begin {
		key: "a".into(),
		tool: task,
	}));
	feed.step(Step::of(Act::Prose("peeking".into())).within(Some("a")));
	feed.pump(&files, async {}).await;
	feed.close(&files).await;
	let transcript = turns_transcript(&session);
	assert_eq!(transcript.head().progress, Progress::Closed(Ending::Lost));
	assert!(
		transcript
			.entries()
			.iter()
			.all(|entry| entry.label.as_str() != "subagent"),
		"no entry links a subagent that never opened"
	);
	let calls = std::fs::read_to_string(session.join("calls.jsonl")).unwrap();
	let changed: Vec<u64> = calls
		.lines()
		.map(|line| serde_json::from_str::<serde_json::Value>(line).unwrap())
		.filter(|call| call["call"] == "change")
		.map(|call| call["base"].as_u64().unwrap())
		.collect();
	assert_eq!(changed, [1], "only the turn's close as lost changes anything");
}

/// A step the run left pending that the session refuses in the close ends
/// the turn's transcript lost.
#[cfg(feature = "test-support")]
#[tokio::test]
async fn a_step_that_fails_in_the_close_ends_the_turn_lost() {
	use crate::bot::harness::Act;
	let root = Scratch::create("bot-feed-close-change-fails");
	let (feed, files, session) = hosted_feed(&root).await;
	std::fs::write(session.join("change-faults"), "unreachable\n").unwrap();
	feed.step(Step::of(Act::Prose("the answer".into())));
	feed.pump(&files, async {}).await;
	feed.close(&files).await;
	assert_eq!(
		turns_transcript(&session).head().progress,
		Progress::Closed(Ending::Lost)
	);
}

/// The end of a streamed answer the record held back, in case it began the
/// no-reply mark, goes with what the turn left pending, so a session that
/// refuses it ends the turn lost.
#[cfg(feature = "test-support")]
#[tokio::test]
async fn a_held_back_end_of_the_answer_that_fails_in_the_close_ends_the_turn_lost() {
	use crate::bot::harness::Act;
	let root = Scratch::create("bot-feed-close-held-fails");
	let (feed, files, session) = hosted_feed(&root).await;
	feed.step(Step::of(Act::Prose("The answer".into())));
	feed.step(Step::of(Act::Prose(" is here [".into())));
	assert!(feed.flush(&files).await, "the answer before its end went");
	std::fs::write(session.join("change-faults"), "unreachable\n").unwrap();
	feed.close(&files).await;
	assert_eq!(
		turns_transcript(&session).head().progress,
		Progress::Closed(Ending::Lost)
	);
}

/// The calls the stand-in at `session` took, as each call's name, base, and
/// text.
#[cfg(feature = "test-support")]
fn taken(session: &std::path::Path) -> Vec<(String, u64, String)> {
	std::fs::read_to_string(session.join("calls.jsonl"))
		.unwrap()
		.lines()
		.map(|line| serde_json::from_str::<serde_json::Value>(line).unwrap())
		.map(|call| {
			(
				call["call"].as_str().unwrap().to_owned(),
				call["base"].as_u64().unwrap(),
				call["text"].as_str().unwrap_or_default().to_owned(),
			)
		})
		.collect()
}

/// The transcript the stand-in at `session` holds as object `object`.
#[cfg(feature = "test-support")]
fn hosted_transcript(session: &std::path::Path, object: u64) -> Transcript {
	serde_json::from_slice(&std::fs::read(session.join(format!("hosted-{object}.json"))).unwrap()).unwrap()
}

/// A feed that sent a tool use still running, whose next change fails.
#[cfg(feature = "test-support")]
async fn running_tool(root: &Scratch) -> (Feed, crate::bot::rooms::files::Files, std::path::PathBuf) {
	use crate::bot::harness::{Act, Tool};
	let (feed, files, session) = hosted_feed(root).await;
	feed.step(Step::of(Act::Begin {
		key: "t".into(),
		tool: Tool::Other {
			name: "probe".into(),
			input: "{}".into(),
		},
	}));
	assert!(feed.flush(&files).await, "the tool use went");
	std::fs::write(session.join("change-faults"), "unreachable\n").unwrap();
	(feed, files, session)
}

/// The close settles a step still running before it closes the turn, and a
/// session that refuses that settle ends the turn lost.
#[cfg(feature = "test-support")]
#[tokio::test]
async fn a_settle_that_fails_in_the_close_ends_the_turn_lost() {
	let root = Scratch::create("bot-feed-close-settle-fails");
	let (feed, files, session) = running_tool(&root).await;
	feed.close(&files).await;
	assert_eq!(
		turns_transcript(&session).head().progress,
		Progress::Closed(Ending::Lost)
	);
}

/// A subagent still running when the turn closes closes with it, and a
/// session that refuses that close ends the turn lost and the subagent's
/// transcript lost too.
#[cfg(feature = "test-support")]
#[tokio::test]
async fn a_subagents_close_that_fails_ends_the_turn_lost() {
	use crate::bot::harness::{Act, Tool};
	let root = Scratch::create("bot-feed-close-subagent-close-fails");
	let (feed, files, session) = hosted_feed(&root).await;
	feed.step(Step::of(Act::Begin {
		key: "a".into(),
		tool: Tool::Agent {
			name: Some("scout".into()),
			summary: Some("Find the loop".into()),
			task: "Find the retry loop.".into(),
		},
	}));
	assert!(feed.flush(&files).await, "the subagent opened");
	std::fs::write(session.join("change-faults"), "unreachable\n").unwrap();
	feed.close(&files).await;
	assert_eq!(
		turns_transcript(&session).head().progress,
		Progress::Closed(Ending::Lost)
	);
	assert_eq!(
		hosted_transcript(&session, 2).head().progress,
		Progress::Closed(Ending::Lost),
		"the lost close reached the subagent"
	);
}

/// A turn's own close that the session refuses is followed by one close as
/// lost. A step after the answer settles the answer's entry, so the close is
/// the first change the session refuses.
#[cfg(feature = "test-support")]
#[tokio::test]
async fn a_turns_close_that_fails_is_followed_by_a_lost_close() {
	use crate::bot::harness::{Act, Tool};
	let root = Scratch::create("bot-feed-close-own-close-fails");
	let (feed, files, session) = hosted_feed(&root).await;
	feed.step(Step::of(Act::Prose("the answer".into())));
	feed.step(Step::of(Act::Begin {
		key: "k".into(),
		tool: Tool::Run { command: "ls".into() },
	}));
	feed.step(Step::of(Act::End {
		key: "k".into(),
		failed: false,
		result: String::new(),
		cut: false,
	}));
	assert!(feed.flush(&files).await, "the answer went");
	std::fs::write(session.join("change-faults"), "unreachable\n").unwrap();
	feed.close(&files).await;
	assert_eq!(
		turns_transcript(&session).head().progress,
		Progress::Closed(Ending::Lost)
	);
	let closes: Vec<String> = taken(&session)
		.into_iter()
		.filter(|(call, base, text)| call == "change" && *base == 1 && text.starts_with(r#"{"progress""#))
		.map(|(_, _, text)| text)
		.collect();
	assert_eq!(
		closes,
		[r#"{"progress":{"closed":"done"}}"#, r#"{"progress":{"closed":"lost"}}"#]
	);
}

/// A feed closes once: a second close sends nothing, after a first that
/// succeeded and left the feed with nothing queued.
#[cfg(feature = "test-support")]
#[tokio::test]
async fn a_second_close_sends_nothing() {
	use crate::bot::harness::Act;
	let root = Scratch::create("bot-feed-close-twice");
	let (feed, files, session) = hosted_feed(&root).await;
	feed.step(Step::of(Act::Prose("the answer".into())));
	feed.close(&files).await;
	assert_eq!(
		turns_transcript(&session).head().progress,
		Progress::Closed(Ending::Done)
	);
	let calls = taken(&session);
	feed.close(&files).await;
	assert_eq!(taken(&session), calls);
}

/// A subagent whose close succeeded gets no lost close when the turn's own
/// close then fails: the turn alone is followed by one close as lost.
#[cfg(feature = "test-support")]
#[tokio::test]
async fn a_closed_subagent_gets_no_lost_close_when_the_turns_close_fails() {
	use crate::bot::harness::{Act, Tool};
	let root = Scratch::create("bot-feed-close-subagent-closed");
	let (feed, files, session) = hosted_feed(&root).await;
	feed.step(Step::of(Act::Begin {
		key: "a".into(),
		tool: Tool::Agent {
			name: Some("scout".into()),
			summary: Some("Find the loop".into()),
			task: "Find the retry loop.".into(),
		},
	}));
	assert!(feed.flush(&files).await, "the subagent opened");
	feed.step(Step::of(Act::End {
		key: "a".into(),
		failed: false,
		result: "Found it.".into(),
		cut: false,
	}));
	assert!(feed.flush(&files).await, "the subagent closed");
	std::fs::write(session.join("change-faults"), "unreachable\n").unwrap();
	feed.close(&files).await;
	let closes = |object| -> Vec<String> {
		taken(&session)
			.into_iter()
			.filter(|(call, base, text)| call == "change" && *base == object && text.starts_with(r#"{"progress""#))
			.map(|(_, _, text)| text)
			.collect()
	};
	assert_eq!(closes(2), [r#"{"progress":{"closed":"done"}}"#]);
	assert_eq!(
		closes(1),
		[r#"{"progress":{"closed":"done"}}"#, r#"{"progress":{"closed":"lost"}}"#]
	);
}
