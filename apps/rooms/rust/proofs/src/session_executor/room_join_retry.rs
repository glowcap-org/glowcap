//! A join whose answer was lost is asked again once its delay passes, within
//! the worker's retry window. Past the window it waits for the person, and
//! their retry reaches that one room through the workspace verb the page calls.
//! A join the room answered with a refusal waits for the person from the start.
use super::*;
use rooms_application::content::session::workspace;
use rooms_glowcap::client::workspace::Workspace;
use tokio::sync::watch;

type Report = (usize, Vec<(managed::MembershipTarget, rooms_runtime::Error)>);

/// Four rooms' joins end with an unknown outcome while a fifth waits past the
/// session's startup bound. The four give up their startup places, so the
/// fifth joins. None is asked again before its delay passes. Retrying one
/// room asks that room only and at once. A retry whose answer is lost shows
/// the join under way and then the fresh failure. Once the delay passes,
/// each room whose answer was lost is asked again once and joins. The room
/// that answered with a refusal is asked again by the person's retry only.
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
	for id in ["room-2", "room-3", "room-4", "room-5"] {
		let mut room = model.clone();
		room.id = rooms_application::fields::Text::new(id.into()).unwrap();
		intent
			.conversations
			.try_push(workspace::Conversation::Room(room))
			.unwrap();
		rooms.push(id.into());
	}
	// Workers start in target order, so the first three take the broken joins
	// and the fourth takes the room's refusal.
	rooms.sort();
	let (uncertain, started) = rooms.split_at(4);
	owner.replace_workspace(&intent).await.unwrap();
	host.send(upstream, "break-next-joins", &[3i64.into()]).await.unwrap();
	host.send(upstream, "refuse-next-joins", &[1i64.into()]).await.unwrap();
	// Bounded waits run on a clock this scenario moves, so it passes every
	// retry window without waiting it out.
	let clock = watch::channel(0u64).0;
	*platform.clock_ms.borrow_mut() = Some(clock.clone());
	let prior = joins.get();
	let (reports, mut reported) = watch::channel::<Report>((0, Vec::new()));
	let history = std::rc::Rc::new(std::cell::RefCell::new(Vec::<Report>::new()));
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
				heard.borrow_mut().push((report.ready, report.failures.clone()));
				reports.send_replace((report.ready, report.failures.clone()));
			},
		)
		.unwrap();
	let lost = |ids: &[String]| ids.iter().map(|id| (id.clone(), "join-uncertain")).collect::<Vec<_>>();
	let refused = (uncertain[3].clone(), "no-such-room");
	let mut waiting = lost(&uncertain[..3]);
	waiting.push(refused.clone());
	settled(&mut reported, started.len(), &waiting).await;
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
	// alone, so no room joins again.
	workspace
		.retry_membership(model.directory.text().as_str().unwrap())
		.await
		.unwrap();
	assert!(
		environment::stays_still(|| joins.get() != prior + 5).await,
		"no room is asked again before its delay passes"
	);
	workspace.retry_membership(&uncertain[1]).await.unwrap();
	waiting.remove(1);
	settled(&mut reported, 2, &waiting).await;
	assert_eq!(joins.get(), prior + 6, "the retry asks its own room only");
	// One room's retry loses its answer again. The report shows the retry
	// under way before the fresh failure, so the page offers the press again.
	host.send(upstream, "break-next-joins", &[1i64.into()]).await.unwrap();
	let target = managed::MembershipTarget::Room(uncertain[0].as_str().into());
	let fails = |failures: &[(managed::MembershipTarget, rooms_runtime::Error)]| {
		failures.iter().any(|(failed, _)| failed == &target)
	};
	history.borrow_mut().clear();
	workspace.retry_membership(&uncertain[0]).await.unwrap();
	let shown = environment::within(5_000, async {
		loop {
			let reports = history.borrow().clone();
			if let Some(under_way) = reports.iter().position(|(_, failures)| !fails(failures))
				&& reports[under_way..].iter().any(|(_, failures)| fails(failures))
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
	settled(&mut reported, 2, &waiting).await;
	assert_eq!(joins.get(), prior + 7);
	// The delay passes, and each room whose answer was lost is asked again
	// once. The room that answered would answer the same, so it is left alone.
	clock.send_replace(10_000);
	settled(&mut reported, 4, &[refused]).await;
	assert_eq!(joins.get(), prior + 9);
	clock.send_replace(20_000);
	assert!(
		environment::stays_still(|| joins.get() != prior + 9).await,
		"a join the room refused is asked again only by the person"
	);
	// A room that grants the join in an answer this side cannot read, as
	// another version of Rooms does, is not asked again either. The seat it
	// granted is given back at once.
	let left = async || host.send(upstream, "leave-count", &[]).await.unwrap().as_i64().unwrap();
	let before = left().await;
	host.send(upstream, "shorten-next-joins", &[1i64.into()]).await.unwrap();
	workspace.retry_membership(&uncertain[3]).await.unwrap();
	settled(&mut reported, 4, &[(uncertain[3].clone(), "answer-unreadable")]).await;
	clock.send_replace(30_000);
	assert!(
		environment::stays_still(|| joins.get() != prior + 10).await,
		"an answer this side cannot read is asked for again only by the person"
	);
	assert_eq!(left().await, before + 1, "the granted seat is given back");
	workspace.retry_membership(&uncertain[3]).await.unwrap();
	settled(&mut reported, 5, &[]).await;
	assert_eq!(joins.get(), prior + 11);
	*platform.clock_ms.borrow_mut() = None;
	activity.close().await.unwrap();
}

/// Wait for a report with `ready` rooms in which exactly the `waiting` ones
/// say why their join stopped, each by its failure code.
async fn settled(reported: &mut watch::Receiver<Report>, ready: usize, waiting: &[(String, &str)]) {
	let found = environment::within(5_000, async {
		loop {
			let (now, failures) = reported.borrow_and_update().clone();
			let stopped = failures.len() == waiting.len()
				&& failures.iter().zip(waiting).all(|((target, failure), (id, code))| {
					*target == managed::MembershipTarget::Room(id.as_str().into())
						&& failure.to_string().starts_with(code)
				});
			if now == ready && stopped {
				return;
			}
			reported.changed().await.unwrap();
		}
	})
	.await;
	assert!(found.is_some(), "rooms did not settle: {:?}", reported.borrow());
}
