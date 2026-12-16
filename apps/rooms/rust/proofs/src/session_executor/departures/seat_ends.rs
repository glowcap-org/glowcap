//! A leave is done once the seat is gone, however it went. A room that
//! asked the member out, or that ended, tells the member's leave that no
//! seat is held, and the leave settles with no failure. A row that joins its
//! room again after its first leave failed gives up that leave, so the leave
//! never ends the row's new seat.
use super::*;

pub(super) async fn run(scene: &Scene<'_>, clock: &watch::Sender<u64>, reported: &mut Reports) {
	gone_seat(scene, reported, "ask-out", "room-16").await;
	gone_seat(scene, reported, "end-room", "room-17").await;
	returned_after_failed_leave(scene, clock, reported).await;
}

/// The room ends the seat itself, by `ending` it, before the row is removed.
async fn gone_seat(scene: &Scene<'_>, reported: &mut Reports, ending: &str, id: &str) {
	let Scene {
		host,
		owner,
		workspace,
		upstream,
		rooms,
		..
	} = scene;
	let rooms = *rooms;
	add_room(owner, workspace, id).await;
	reported
		.reached("the joined room", |report| {
			report.ready == rooms + 1 && report.failures.is_empty()
		})
		.await;
	host.send(upstream, ending, &[]).await.unwrap();
	let from = reported.seen;
	remove_room(owner, workspace, id).await;
	let answered = environment::within(5_000, async {
		while host.send(upstream, "seat-gone", &[]).await.unwrap() == Argument::Boolean(true) {
			environment::yield_turn().await;
		}
	})
	.await;
	assert!(answered.is_some(), "the removed room's leave never reached the room");
	reported
		.reached("the settled leave", |report| {
			report.ready == rooms && report.failures.is_empty()
		})
		.await;
	// The settled leave is gone from the leaving set, so no later attempt
	// reports it failed either.
	environment::within(500, std::future::pending::<()>()).await;
	let history = reported.history.borrow().clone();
	assert!(
		history[from..].iter().all(|report| report.leave_of(id).is_none()),
		"a leave the room answered with no seat failed: {:?}",
		&history[from..]
	);
}

/// A joined room's leave is refused, and the row comes back before the leave
/// tries again. The row's join takes the seat, so the leave is given up and
/// never reaches the room after its backoff.
async fn returned_after_failed_leave(scene: &Scene<'_>, clock: &watch::Sender<u64>, reported: &mut Reports) {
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
	let id = "room-18";
	add_room(owner, workspace, id).await;
	reported
		.reached("the joined room", |report| {
			report.ready == rooms + 1 && report.failures.is_empty()
		})
		.await;
	host.send(upstream, "refuse-next-leaves", &[1i64.into()]).await.unwrap();
	remove_room(owner, workspace, id).await;
	reported
		.reached("the refused leave", |report| {
			report.failures.len() == 1 && report.leave_of(id).is_some()
		})
		.await;
	let left = retirements.get();
	add_room(owner, workspace, id).await;
	reported
		.reached("the returned room", |report| {
			report.ready == rooms + 1 && report.failures.is_empty()
		})
		.await;
	let now = *clock.borrow();
	clock.send_replace(now + 600_000);
	environment::within(1_000, std::future::pending::<()>()).await;
	assert_eq!(retirements.get(), left, "the given-up leave reached the room");
	remove_room(owner, workspace, id).await;
	reported
		.reached("the room left", |report| {
			report.ready == rooms && report.failures.is_empty()
		})
		.await;
}
