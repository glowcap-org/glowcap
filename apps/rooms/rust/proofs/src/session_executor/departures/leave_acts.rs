//! A leave is its own target. A changed room's old seat leaves under the
//! leave's own id, so its failure, its retry, and the retry's answer never
//! touch the row whose change retired that seat. A leave the room refuses
//! for good is not tried again: the report marks it final, and only then
//! can the person dismiss it.
use super::journal::newest;
use super::*;

pub(super) async fn run(scene: &Scene<'_>, clock: &watch::Sender<u64>, reported: &mut Reports) {
	changed_room(scene, reported).await;
	refused_for_good(scene, clock, reported).await;
}

/// The person moves a joined row to another room while the old room
/// refuses its leave. The row's change is answered with the new room
/// joined, and the old seat's leave fails under its own id. Retrying it is
/// under way and answered under that id alone.
async fn changed_room(scene: &Scene<'_>, reported: &mut Reports) {
	let Scene {
		host,
		owner,
		workspace,
		upstream,
		retirements,
		rooms,
		..
	} = scene;
	let rooms = *rooms;
	let id = "room-22";
	add_room(owner, workspace, id).await;
	reported
		.reached("the joined room", |report| {
			report.ready == rooms + 1 && report.failures.is_empty()
		})
		.await;
	host.send(upstream, "refuse-next-leaves", &[1i64.into()]).await.unwrap();
	let mut intent = workspace.snapshot().await.unwrap().intent;
	let moved = intent
		.conversations
		.as_mut_slice()
		.iter_mut()
		.find_map(|row| match row {
			workspace::Conversation::Room(room) if room.id.text().as_str() == Some(id) => Some(room),
			_ => None,
		})
		.unwrap();
	// Another publication under another name is another room, so the row's
	// next join takes a new seat and the old one lingers until its leave.
	moved.name = rooms_application::fields::Text::new("room-22-moved".into()).unwrap();
	moved.publication = Some(rooms_application::fields::Text::new("moved".into()).unwrap());
	owner.replace_workspace(&intent).await.unwrap();
	let changed = workspace.membership_changed(id).await.unwrap();
	reported
		.reached("the moved room beside its old seat", |report| {
			report.answers(id, changed)
				&& report.ready == rooms + 1
				&& report.failures.len() == 1
				&& report.leave_of(id).is_some()
		})
		.await;
	let leave = reported.last().leave_of(id).unwrap();
	assert_ne!(leave, id, "the old seat's leave is named apart from its row");
	// The session still tries this leave, so giving it up would keep the
	// seat without saying so.
	assert!(
		workspace.dismiss_leave(&leave).await.is_err(),
		"a leave still tried was dismissed"
	);
	let left = retirements.get();
	let from = reported.seen;
	let generation = workspace.retry_leave(&leave).await.unwrap();
	reported
		.reached("the answered leave", |report| {
			report.answers_leave(&leave, generation) && report.failures.is_empty()
		})
		.await;
	assert_eq!(retirements.get(), left + 1, "the retry ends the old seat");
	let history = reported.history.borrow().clone();
	let answer = history[from..]
		.iter()
		.position(|report| report.answers_leave(&leave, generation))
		.unwrap();
	assert!(
		history[from..from + answer]
			.iter()
			.any(|report| report.leaves_retrying.contains(&leave)),
		"no report showed the leave's retry under way: {:?}",
		&history[from..]
	);
	assert!(
		history[from..].iter().all(|report| report.retrying.is_empty()
			&& !report.answered.contains_key(&leave)
			&& report.answered.get(id).is_none_or(|answered| *answered < generation)),
		"the leave's retry reached a row's answers: {:?}",
		&history[from..]
	);
	remove_room(owner, workspace, id).await;
	reported
		.reached("the room left", |report| {
			report.ready == rooms && report.failures.is_empty()
		})
		.await;
}

/// The room answers a removed row's leave as a verb it does not know. The
/// report marks the leave final, no backoff sends it again, no retry is
/// taken, and the person's dismissal clears it.
async fn refused_for_good(scene: &Scene<'_>, clock: &watch::Sender<u64>, reported: &mut Reports) {
	let Scene {
		host,
		owner,
		workspace,
		upstream,
		retirements,
		rooms,
		..
	} = scene;
	let rooms = *rooms;
	let id = "room-23";
	add_room(owner, workspace, id).await;
	reported
		.reached("the joined room", |report| {
			report.ready == rooms + 1 && report.failures.is_empty()
		})
		.await;
	host.send(upstream, "forget-next-leaves", &[1i64.into()]).await.unwrap();
	remove_room(owner, workspace, id).await;
	reported
		.reached("the refused leave", |report| {
			report.ready == rooms && report.failures.len() == 1 && report.leave_of(id).is_some()
		})
		.await;
	let leave = reported.last().leave_of(id).unwrap();
	let report = newest(workspace).await;
	assert_eq!(report["failures"][0]["target"]["id"], leave.as_str(), "{report}");
	assert_eq!(report["failures"][0]["final"], true, "{report}");
	let left = retirements.get();
	let now = *clock.borrow();
	clock.send_replace(now + 600_000);
	environment::within(1_000, std::future::pending::<()>()).await;
	assert_eq!(retirements.get(), left, "a leave refused for good was sent again");
	assert!(
		workspace.retry_leave(&leave).await.is_err(),
		"a leave refused for good takes no retry"
	);
	let generation = workspace.dismiss_leave(&leave).await.unwrap();
	reported
		.reached("the dismissed leave", |report| {
			report.answers_leave(&leave, generation) && report.failures.is_empty()
		})
		.await;
}
