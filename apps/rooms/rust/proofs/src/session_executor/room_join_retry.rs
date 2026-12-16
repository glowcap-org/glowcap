//! A join whose outcome is unknown waits for the person, and their retry
//! reaches that one room through the workspace verb the page calls.
use super::*;
use rooms_application::content::session::workspace;
use rooms_glowcap::client::workspace::Workspace;
use tokio::sync::watch;

type Report = (usize, Vec<(managed::MembershipTarget, rooms_runtime::Error)>);
/// One report with the generation it answers for each row.
type Answer = (
	usize,
	Vec<(managed::MembershipTarget, rooms_runtime::Error)>,
	std::collections::BTreeMap<String, u64>,
);

/// Four rooms' joins end with an unknown outcome while a fifth waits past the
/// session's startup bound. The four give up their startup places, so the
/// fifth joins. Time past every retry window admits none of the four again,
/// and retrying one room admits that room only. Each retry is answered by
/// the report that holds its outcome, and the page's press settles on that
/// report. Once one room alone still fails, a retry that ends unknown again
/// shows the join under way and then answers with the fresh failure, so the
/// press works for a second retry. While another room's admission holds
/// reconciliation, a retry is answered as soon as its own room's outcome is
/// known, whether it fails, joins, or has nothing to retry.
pub(super) async fn run(
	host: &Host,
	owner: &managed::Session<Platform>,
	source: &Ref,
	platform: &Platform,
	upstream: &Ref,
	joins: &Cell<usize>,
) {
	let workspace = Workspace::local(host.clone(), platform.clone(), source.clone());
	let mut intent = workspace.snapshot().await.unwrap().intent;
	let mut rooms = Vec::new();
	for row in intent.conversations.as_mut_slice() {
		let workspace::Conversation::Room(room) = row else {
			continue;
		};
		room.retire_connection();
		room.reconnect = workspace::Reconnect::Requested;
		rooms.push(room.id.text().as_str().unwrap().to_owned());
	}
	let workspace::Conversation::Room(model) = intent.conversations.as_slice()[0].clone() else {
		unreachable!()
	};
	for id in ["room-3", "room-4", "room-5"] {
		let mut room = model.clone();
		room.id = rooms_application::fields::Text::new(id.into()).unwrap();
		intent
			.conversations
			.try_push(workspace::Conversation::Room(room))
			.unwrap();
		rooms.push(id.into());
	}
	// Workers start in target order, so the first four take the broken joins.
	rooms.sort();
	let (uncertain, started) = rooms.split_at(4);
	owner.replace_workspace(&intent).await.unwrap();
	host.send(upstream, "break-next-joins", &[4i64.into()]).await.unwrap();
	// Bounded waits run on a clock this scenario moves, so it passes every
	// retry window without waiting it out.
	let clock = watch::channel(0u64).0;
	*platform.clock_ms.borrow_mut() = Some(clock.clone());
	let prior = joins.get();
	let (reports, mut reported) = watch::channel::<Report>((0, Vec::new()));
	let history = std::rc::Rc::new(std::cell::RefCell::new(Vec::<Answer>::new()));
	let heard = history.clone();
	let mut activity = owner
		.supervise_workspace(
			source,
			"ocapn://member.id",
			realization::Entropy::seeded(600),
			managed::MembershipKinds::ROOMS,
			|_| Box::new(|_| Ok(Argument::Void)),
			move |report| {
				let report = report.expect("workspace activity admission");
				heard
					.borrow_mut()
					.push((report.ready, report.failures.clone(), report.answered.clone()));
				reports.send_replace((report.ready, report.failures.clone()));
			},
		)
		.unwrap();
	settled(&mut reported, started.len(), uncertain).await;
	assert_eq!(joins.get(), prior + 5);
	assert!(
		workspace.held_effects().await.unwrap().is_empty(),
		"an unknown admission keeps no place"
	);
	// The session takes a retry only for a row it holds. An id as wide as the
	// bound allows, counted in UTF-16 units, is refused for that alone.
	for absent in ["absent".to_owned(), "界".repeat(workspace::MAX_ID_UNITS)] {
		let refused = workspace.retry_membership(&absent).await.unwrap_err();
		assert!(refused.to_string().contains("holds no membership"), "{refused}");
	}
	// A held directory's retry is taken, and its working registration is left
	// alone, so no room joins again. With nothing to retry, the report taken
	// at once answers it.
	let directory = model.directory.text().as_str().unwrap();
	let generation = workspace.retry_membership(directory).await.unwrap();
	let answer = answered(&history, directory, generation).await;
	assert!(
		!answer
			.1
			.iter()
			.any(|(target, _)| target == &managed::MembershipTarget::Directory(directory.into())),
		"the answer holds no failure for the directory: {answer:?}"
	);
	clock.send_replace(600_000);
	assert!(
		environment::stays_still(|| joins.get() != prior + 5).await,
		"time alone admits no room again"
	);
	history.borrow_mut().clear();
	let generation = workspace.retry_membership(&uncertain[1]).await.unwrap();
	let mut waiting = vec![uncertain[0].clone(), uncertain[2].clone(), uncertain[3].clone()];
	settled(&mut reported, 2, &waiting).await;
	assert_eq!(joins.get(), prior + 6, "the retry admits its own room only");
	let answer = answered(&history, &uncertain[1], generation).await;
	assert_eq!(answer.0, 2, "the answer holds the room joined: {answer:?}");
	for id in &uncertain[2..] {
		workspace.retry_membership(id).await.unwrap();
	}
	waiting.truncate(1);
	settled(&mut reported, 4, &waiting).await;
	assert_eq!(joins.get(), prior + 8);
	// One room alone fails. Its retry ends unknown again, and the report
	// shows the retry under way before the fresh failure.
	host.send(upstream, "break-next-joins", &[1i64.into()]).await.unwrap();
	let target = managed::MembershipTarget::Room(uncertain[0].as_str().into());
	let fails = |failures: &[(managed::MembershipTarget, rooms_runtime::Error)]| {
		failures.iter().any(|(failed, _)| failed == &target)
	};
	history.borrow_mut().clear();
	let generation = workspace.retry_membership(&uncertain[0]).await.unwrap();
	// The press that started this retry learns of it, and then of its
	// fresh failure, so the page offers the press again.
	let shown = environment::within(5_000, async {
		loop {
			let reports = history.borrow().clone();
			if let Some(under_way) = reports.iter().position(|(_, failures, _)| !fails(failures))
				&& reports[under_way..].iter().any(|(_, failures, _)| fails(failures))
			{
				return;
			}
			environment::yield_turn().await;
		}
	})
	.await;
	assert!(
		shown.is_some(),
		"the retry did not show its join under way and then its fresh failure: {:?}",
		history.borrow()
	);
	let answer = answered(&history, &uncertain[0], generation).await;
	assert!(fails(&answer.1), "the answer holds the fresh failure: {answer:?}");
	assert_eq!(joins.get(), prior + 9);
	// A second room's join ends unknown too.
	host.send(upstream, "break-next-joins", &[1i64.into()]).await.unwrap();
	let mut grown = workspace.snapshot().await.unwrap().intent;
	let mut room = model.clone();
	room.id = rooms_application::fields::Text::new("room-7".into()).unwrap();
	grown
		.conversations
		.try_push(workspace::Conversation::Room(room))
		.unwrap();
	owner.replace_workspace(&grown).await.unwrap();
	settled(&mut reported, 4, &[uncertain[0].clone(), "room-7".into()]).await;
	assert_eq!(joins.get(), prior + 10);
	// Each retry is answered once its own room's outcome is known, while
	// reconciliation waits on another room's admission for as long as the
	// session's bound allows.
	platform.only.set(Some("EffectStatus"));
	let named = platform.named_waits.get();
	platform.stalling.set(1);
	platform.stalled.set(true);
	let mut grown = workspace.snapshot().await.unwrap().intent;
	let mut room = model.clone();
	room.id = rooms_application::fields::Text::new("room-6".into()).unwrap();
	grown
		.conversations
		.try_push(workspace::Conversation::Room(room))
		.unwrap();
	let joined = joins.get();
	owner.replace_workspace(&grown).await.unwrap();
	// The new room's join reaches the room before its status is held, so the
	// next join the room breaks is the retry's.
	let held = environment::within(5_000, async {
		while platform.named_waits.get() == named || joins.get() == joined {
			environment::yield_turn().await;
		}
	})
	.await;
	assert!(held.is_some(), "the new room's admission never started");
	// A retry that fails again is answered with that failure.
	host.send(upstream, "break-next-joins", &[1i64.into()]).await.unwrap();
	history.borrow_mut().clear();
	let generation = workspace.retry_membership(&uncertain[0]).await.unwrap();
	let answer = answered(&history, &uncertain[0], generation).await;
	assert!(fails(&answer.1), "the answer holds the fresh failure: {answer:?}");
	assert_eq!(joins.get(), prior + 12);
	// A retry that joins is answered with the room joined.
	history.borrow_mut().clear();
	let generation = workspace.retry_membership(&uncertain[0]).await.unwrap();
	let answer = answered(&history, &uncertain[0], generation).await;
	assert!(
		answer.0 == 5 && !fails(&answer.1),
		"the answer holds the room joined: {answer:?}"
	);
	assert_eq!(joins.get(), prior + 13);
	// A removed row's failure leaves the next report, before reconciliation
	// waits on any admission.
	let mut shrunk = workspace.snapshot().await.unwrap().intent;
	let added = shrunk
		.conversations
		.as_slice()
		.iter()
		.position(|row| matches!(row, workspace::Conversation::Room(room) if room.id.text().as_str() == Some("room-7")))
		.unwrap();
	shrunk.conversations.remove(added);
	owner.replace_workspace(&shrunk).await.unwrap();
	settled(&mut reported, 5, &[]).await;
	// A joined room has nothing to retry. The session still answers with a
	// report, and only a report moves the page off its wait.
	history.borrow_mut().clear();
	let generation = workspace.retry_membership(&uncertain[0]).await.unwrap();
	let answer = answered(&history, &uncertain[0], generation).await;
	assert!(
		answer.0 == 5 && answer.1.is_empty(),
		"the answer holds the room joined: {answer:?}"
	);
	platform.stalled.set(false);
	platform.only.set(None);
	settled(&mut reported, 6, &[]).await;
	assert_eq!(joins.get(), prior + 13);
	let mut shrunk = workspace.snapshot().await.unwrap().intent;
	let added = shrunk
		.conversations
		.as_slice()
		.iter()
		.position(|row| matches!(row, workspace::Conversation::Room(room) if room.id.text().as_str() == Some("room-6")))
		.unwrap();
	shrunk.conversations.remove(added);
	owner.replace_workspace(&shrunk).await.unwrap();
	settled(&mut reported, 5, &[]).await;
	*platform.clock_ms.borrow_mut() = None;
	activity.close().await.unwrap();
}

/// Wait for the report that answers the retry of row `id` at `generation`,
/// and answer it.
async fn answered(history: &std::cell::RefCell<Vec<Answer>>, id: &str, generation: u64) -> Answer {
	let found = environment::within(5_000, async {
		loop {
			let answer = history
				.borrow()
				.iter()
				.find(|(_, _, answered)| answered.get(id).is_some_and(|held| *held >= generation))
				.cloned();
			if let Some(answer) = answer {
				return answer;
			}
			environment::yield_turn().await;
		}
	})
	.await;
	found.unwrap_or_else(|| panic!("the retry of {id} was never answered: {:?}", history.borrow()))
}

/// Wait for a report with `ready` rooms in which exactly `uncertain` wait on
/// a join whose outcome is unknown.
async fn settled(reported: &mut watch::Receiver<Report>, ready: usize, uncertain: &[String]) {
	let found = environment::within(5_000, async {
		loop {
			let (now, failures) = reported.borrow_and_update().clone();
			let waiting = failures
				.iter()
				.filter(|(_, failure)| failure.to_string().contains("join-uncertain"))
				.map(|(target, _)| target.clone())
				.collect::<Vec<_>>();
			let expected = uncertain
				.iter()
				.map(|id| managed::MembershipTarget::Room(id.as_str().into()))
				.collect::<Vec<_>>();
			if now == ready && failures.len() == expected.len() && waiting == expected {
				return;
			}
			reported.changed().await.unwrap();
		}
	})
	.await;
	assert!(found.is_some(), "rooms did not settle: {:?}", reported.borrow());
}
