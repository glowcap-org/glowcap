//! A standing change that a room loses or stalls gives up its receipt, so it
//! holds no place in the session's request list, and is sent again once the
//! room answers or the person retries.
use super::membership_standing::{applied, command, deliver_until};
use super::*;
use rooms_glowcap::client::workspace::{self, Command, EffectStatus, Workspace};

/// A standing change whose promise breaks after it reached the room settles
/// with its outcome unknown. The membership gives up that receipt. It sends
/// the same value again once the room delivers to its inbox after the retry
/// delay, and a value set back to the one acknowledged before the break is
/// sent at once.
pub(super) async fn broken(
	host: &Host,
	workspace: &Workspace<Platform>,
	seat: &Ref,
	callback: &Ref,
	platform: &Platform,
	live: &managed::Membership<Platform>,
) -> usize {
	let sent = host.send(seat, "standing-count", &[]).await.unwrap().as_i64().unwrap();
	lose_standing(host, workspace, seat, 15, "away").await;
	// The room has not applied the value, and nothing newer is set. A call
	// the room delivers after the delay shows it answers, and the same value
	// goes again.
	let delivered = deliver_past_gap(host, callback, platform, 2_000, async || {
		host.send(seat, "last-standing", &[]).await.unwrap().as_str() == Some("away")
	})
	.await;
	assert_eq!(
		host.send(seat, "standing-count", &[]).await.unwrap().as_i64(),
		Some(sent + 1),
		"the room took the value whose outcome was unknown"
	);
	lose_standing(host, workspace, seat, 16, "back later").await;
	command(workspace, 17, "setStanding", &["away"]).await;
	assert!(
		environment::within(2_000, async {
			while host.send(seat, "standing-count", &[]).await.unwrap().as_i64() != Some(sent + 2) {
				environment::yield_turn().await;
			}
		})
		.await
		.is_some(),
		"the value acknowledged before the break did not reach the room again"
	);
	applied(host, seat, "away").await;
	assert!(
		environment::within(2_000, async {
			loop {
				if live.ready().await.is_ok() {
					break;
				}
				environment::yield_turn().await;
			}
		})
		.await
		.is_some(),
		"membership readiness did not recover: {:?}",
		live.status()
	);
	command(workspace, 18, "setStanding", &[""]).await;
	applied(host, seat, "").await;
	delivered
}
/// Set standing `value` and have the room lose it after it arrived, so its
/// outcome reads unknown and the room keeps its earlier value.
/// A busy room that keeps losing the same standing change is sent it again
/// only once the gap since the last loss has passed, and the gap doubles with
/// each loss in a row. A delivery inside the gap sends nothing, and one after
/// it sends the value once more.
pub(super) async fn busy(
	host: &Host,
	workspace: &Workspace<Platform>,
	seat: &Ref,
	callback: &Ref,
	platform: &Platform,
) {
	let refusals = || async {
		host.send(seat, "standing-refusals", &[])
			.await
			.unwrap()
			.as_i64()
			.unwrap()
	};
	lose_standing(host, workspace, seat, 19, "busy").await;
	// The first loss leaves a gap of about one second and the second about
	// two. Each round moves the clock by `ahead` before the room delivers.
	for (round, ahead, sent) in [(1, 0, false), (2, 1_300, true), (3, 1_300, false), (4, 2_500, true)] {
		let before = refusals().await;
		host.send(seat, "break-next-standing", &[]).await.unwrap();
		platform.ahead_ms.set(platform.ahead_ms.get() + ahead);
		host.send(callback, "notify", &[]).await.unwrap();
		if sent {
			assert!(
				environment::within(2_000, async {
					while refusals().await == before {
						environment::yield_turn().await;
					}
				})
				.await
				.is_some(),
				"delivery {round} did not send the lost value again"
			);
		} else {
			let moved = std::rc::Rc::new(Cell::new(false));
			let probe = async {
				while refusals().await == before {
					environment::yield_turn().await;
				}
				moved.set(true);
			};
			let _ = environment::within(1_000, probe).await;
			assert!(!moved.get(), "delivery {round} inside the gap sent the value again");
		}
	}
	command(workspace, 20, "setStanding", &[""]).await;
	applied(host, seat, "").await;
}
async fn lose_standing(host: &Host, workspace: &Workspace<Platform>, seat: &Ref, number: usize, value: &str) {
	let refusals = host.send(seat, "standing-refusals", &[]).await.unwrap().as_i64();
	host.send(seat, "break-next-standing", &[]).await.unwrap();
	command(workspace, number, "setStanding", &[value]).await;
	assert!(
		environment::within(2_000, async {
			while host.send(seat, "standing-refusals", &[]).await.unwrap().as_i64() == refusals {
				environment::yield_turn().await;
			}
		})
		.await
		.is_some(),
		"the upstream must actually break its promise before this recovery proof"
	);
}

/// Prepare and submit a post to the room, answering the command once the
/// session admitted it.
pub(super) async fn post(workspace: &Workspace<Platform>, id: &str) -> Option<Command<Platform>> {
	let snapshot = workspace.snapshot().await.unwrap();
	let command = workspace
		.prepare_command(id, snapshot.revision, "say", &["conversation".into(), id.into()])
		.await
		.unwrap();
	match command.submit().await {
		Ok(EffectStatus::Conflict) | Err(_) => None,
		Ok(_) => Some(command),
	}
}
/// Paused posts and a paused standing change fill the session's request list.
/// The membership gives up the standing change's receipt, so a person's next
/// post is still admitted, and nothing stays held once the posts are released.
pub(super) async fn stalled(
	host: &Host,
	workspace: &Workspace<Platform>,
	seat: &Ref,
	platform: &Platform,
	live: &managed::Membership<Platform>,
) {
	platform.only.set(Some("EffectResult"));
	platform.expired.set(true);
	let paused = platform.expired_waits.get();
	let mut posts = Vec::new();
	for number in 1..custody::MAX_EFFECTS {
		let id = format!("stalled-post-{number}");
		posts.push(post(workspace, &id).await.expect("a post within the bound is admitted"));
	}
	command(workspace, 18, "setRoomStanding", &["conversation", "stalled"]).await;
	assert!(
		environment::within(2_000, async {
			while platform.expired_waits.get() < paused + custody::MAX_EFFECTS {
				environment::yield_turn().await;
			}
		})
		.await
		.is_some(),
		"{} of {} requests paused, membership {:?}",
		platform.expired_waits.get() - paused,
		custody::MAX_EFFECTS,
		live.status()
	);
	let admitted = environment::within(3_000, async {
		let mut attempt = 0;
		loop {
			if let Some(command) = post(workspace, &format!("stalled-post-after-{attempt}")).await {
				break command;
			}
			attempt += 1;
			environment::yield_turn().await;
		}
	})
	.await;
	posts.push(admitted.expect("a stalled standing change kept the request list full"));
	platform.expired.set(false);
	platform.only.set(None);
	for post in &posts {
		assert_eq!(post.release().await.unwrap(), workspace::Release::Released);
	}
	retry_until(live, async || {
		host.send(seat, "last-standing", &[]).await.unwrap().as_str() == Some("stalled")
	})
	.await;
	assert_eq!(workspace.held_effects().await.unwrap(), Vec::<String>::new());
	command(workspace, 19, "setRoomStanding", &["conversation"]).await;
	applied(host, seat, "").await;
}

/// A resend that stalls until its outcome reads unknown, twice over, each
/// stall running longer than a minute, is sent again when the room next
/// delivers, with no retry from the person. Each stalled send reaches the
/// room, and only its observation expires. A send's observation can expire
/// before its call reaches the room, so sends are counted by their stalls.
pub(super) async fn stalls_twice(
	host: &Host,
	workspace: &Workspace<Platform>,
	seat: &Ref,
	callback: &Ref,
	platform: &Platform,
) -> usize {
	let count = || async { host.send(seat, "standing-count", &[]).await.unwrap().as_i64().unwrap() };
	let sent = count().await;
	platform.only.set(Some("EffectResult"));
	platform.expired.set(true);
	let before = platform.expired_waits.get();
	let stalled = || platform.expired_waits.get() - before;
	command(workspace, 21, "setStanding", &["twice"]).await;
	assert!(
		environment::within(2_000, async {
			while stalled() == 0 {
				environment::yield_turn().await;
			}
		})
		.await
		.is_some(),
		"the first send did not stall"
	);
	let mut delivered = 0;
	for sends in [2, 3] {
		// The stall read unknown only once its observation's deadline passed.
		delivered += deliver_past_gap(host, callback, platform, 120_000, async || stalled() >= sends).await;
	}
	platform.expired.set(false);
	platform.only.set(None);
	// Every stalled send reached the room, and the next one is acknowledged.
	let reached = || async { count().await == sent + i64::try_from(stalled()).unwrap() + 1 };
	delivered += deliver_past_gap(host, callback, platform, 120_000, reached).await;
	applied(host, seat, "twice").await;
	command(workspace, 22, "setStanding", &[""]).await;
	applied(host, seat, "").await;
	delivered
}

/// Deliver from the room until `done`, moving the clock `ahead` before each
/// delivery so it lands past the gap since the last loss. The membership may
/// give up the lost receipt only after the first delivery arrives, and then
/// the gap counts from there.
async fn deliver_past_gap(
	host: &Host,
	callback: &Ref,
	platform: &Platform,
	ahead: u64,
	done: impl AsyncFn() -> bool,
) -> usize {
	deliver_until(host, callback, async || {
		if done().await {
			return true;
		}
		platform.ahead_ms.set(platform.ahead_ms.get() + ahead);
		false
	})
	.await
}
/// Ask the membership to retry until `done`. The worker may still hold the
/// released change when the first retry arrives.
async fn retry_until(live: &managed::Membership<Platform>, done: impl AsyncFn() -> bool) {
	assert!(
		environment::within(2_000, async {
			while !done().await {
				live.retry();
				for _ in 0..4 {
					environment::yield_turn().await;
				}
			}
		})
		.await
		.is_some(),
		"the retry did not send the change again: {:?}",
		live.status()
	);
}
