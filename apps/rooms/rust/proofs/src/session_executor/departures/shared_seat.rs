//! Two rows that reach one room on one connection hold one seat, the one the
//! later join took. Each join carries its own token, so removing the earlier
//! row sends a leave that names a seat no longer there. The room answers that
//! no such seat is held, the leave settles with no failure, and the later
//! row's seat stays.
use super::*;

pub(super) async fn run(scene: &Scene<'_>, reported: &mut Reports) {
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
	let (earlier, later) = ("room-30", "room-31");
	let seated = async || host.send(upstream, "seated", &[]).await.unwrap().as_i64();
	let entrance_leaves = async || host.send(upstream, "entrance-leaves", &[]).await.unwrap().as_i64();
	// The earlier row's join lands with its answer lost, so the session holds
	// no seat reference and leaves through the entrance.
	host.send(upstream, "land-next-joins", &[1i64.into()]).await.unwrap();
	add_room(owner, workspace, earlier).await;
	reported
		.reached("the landed join", |report| {
			report.ready == rooms
				&& report.failures.len() == 1
				&& report.failures[0].1.to_string().contains("join-uncertain")
		})
		.await;
	add_room(owner, workspace, later).await;
	reported
		.reached("the later row's seat", |report| {
			report.ready == rooms + 1 && report.failures.len() == 1
		})
		.await;
	let (answered, left) = (entrance_leaves().await, retirements.get());
	remove_room(owner, workspace, earlier).await;
	reported
		.reached("the removed earlier row", |report| {
			report.ready == rooms + 1 && report.failures.is_empty()
		})
		.await;
	let sent = environment::within(5_000, async {
		while entrance_leaves().await == answered {
			environment::yield_turn().await;
		}
	})
	.await;
	assert!(sent.is_some(), "the earlier row sent no leave through the entrance");
	assert_eq!(
		seated().await,
		Some(1),
		"the earlier row's leave ended the later row's seat"
	);
	assert_eq!(retirements.get(), left, "the later row's seat was left");
	remove_room(owner, workspace, later).await;
	reported
		.reached("the removed later row", |report| {
			report.ready == rooms && report.failures.is_empty()
		})
		.await;
}
