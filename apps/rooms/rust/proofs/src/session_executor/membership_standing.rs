//! Standing inheritance is reconciled by the actual membership worker, including
//! explicit empty overrides, source suspension and unrelated content changes.
use super::*;
use rooms_glowcap::client::workspace::{self, Command, EffectStatus, Workspace};

pub(super) async fn command(workspace: &Workspace<Platform>, number: usize, name: &str, args: &[&str]) {
	for attempt in 0..4 {
		let snapshot = workspace.snapshot().await.unwrap();
		let command = workspace
			.prepare_command(
				&format!("standing-proof-{name}-{number}"),
				snapshot.revision,
				name,
				&args.iter().map(|value| (*value).into()).collect::<Vec<_>>(),
			)
			.await
			.unwrap();
		let status = command.submit().await.unwrap();
		if status == EffectStatus::Conflict {
			assert!(attempt < 3, "standing gesture repeatedly conflicted before admission");
			continue;
		}
		assert_eq!(status, EffectStatus::Committed);
		return;
	}
}
pub(super) async fn applied(host: &Host, seat: &Ref, reason: &str) {
	assert!(
		environment::within(2_000, async {
			loop {
				if host.send(seat, "last-standing", &[]).await.unwrap().as_str() == Some(reason) {
					break;
				}
				environment::yield_turn().await;
			}
		})
		.await
		.is_some(),
		"membership did not apply {reason:?}"
	);
}
pub(super) async fn profile(
	host: &Host,
	owner: &managed::Session<Platform>,
	workspace: &Workspace<Platform>,
	seat: &Ref,
	callback: &Ref,
	live: &managed::Membership<Platform>,
) -> usize {
	async fn wait(live: &managed::Membership<Platform>, host: &Host, seat: &Ref, kind: &str, about: &str, count: i64) {
		let expected = Argument::List(vec![kind.into(), about.into(), count.into()]);
		assert!(
			environment::within(2_000, async {
				while host.send(seat, "last-profile", &[]).await.unwrap() != expected {
					environment::yield_turn().await;
				}
			})
			.await
			.is_some(),
			"profile {kind:?}/{about:?} call {count} did not settle: {:?}, seat {:?}",
			live.status(),
			host.send(seat, "last-profile", &[]).await
		);
	}
	use rooms_application::content::permissions::Permission::{InteractWorkspace, ObserveWorkspace, ReplaceWorkspace};
	let policy = rooms_glowcap::policy::descriptor().unwrap();
	let facet = |permission: rooms_application::content::permissions::Permission| {
		policy
			.value_for_kind(session::KIND, &[ObserveWorkspace.key(), permission.key()], &[])
			.unwrap()
	};
	let (limited, _) = owner
		.derive(facet(InteractWorkspace), 1, ControlPowers::default())
		.await
		.unwrap();
	let posting = Workspace::local(host.clone(), Platform::default(), limited);
	let base = workspace.snapshot().await.unwrap().revision;
	let blocked = posting
		.prepare_command(
			"posting-only-profile",
			base,
			"setRoomProfile",
			&["conversation".into(), "bot".into(), "Unauthorized".into()],
		)
		.await
		.unwrap();
	assert!(
		blocked.submit().await.is_err(),
		"posting-only access cannot declare who is speaking"
	);
	command(&posting, 12, "declareBot", &["conversation", ""]).await;
	assert_eq!(
		workspace
			.snapshot()
			.await
			.unwrap()
			.intent
			.room("conversation")
			.unwrap()
			.profile
			.kind,
		rooms_application::room::profile::MemberKind::Bot,
		"an access that speaks as the member may say it is a bot"
	);
	let (limited, _) = owner
		.derive(facet(ReplaceWorkspace), 1, ControlPowers::default())
		.await
		.unwrap();
	let editor = Workspace::local(host.clone(), Platform::default(), limited);
	command(&editor, 13, "setRoomProfile", &["conversation", "bot", "Tests links"]).await;
	let snapshot = workspace.snapshot().await.unwrap();
	assert_eq!(
		snapshot.intent.room("conversation").unwrap().profile.about(),
		"Tests links"
	);
	wait(live, host, seat, "", "", 0).await;
	host.send(
		callback,
		"notify",
		&["room".into(), "".into(), "carries".into(), "profiles".into()],
	)
	.await
	.unwrap();
	wait(live, host, seat, "bot", "Tests links", 1).await;
	let current = workspace.snapshot().await.unwrap();
	let row = current.intent.room("conversation").unwrap();
	let replay = editor
		.prepare_command(
			"another-writer-profile",
			current.revision,
			"applyRoomProfile",
			&[
				"conversation".into(),
				serde_json::to_string(&row.seat.unwrap()).unwrap(),
				"bot".into(),
				"Tests links".into(),
			],
		)
		.await
		.unwrap();
	assert!(
		replay.submit().await.is_err(),
		"only the original membership source can synchronize"
	);
	command(&editor, 14, "setRoomProfile", &["conversation", "", ""]).await;
	wait(live, host, seat, "", "", 2).await;
	// A profile change the room loses is sent again once the room delivers,
	// with no retry from the person.
	let refusals = host.send(seat, "profile-refusals", &[]).await.unwrap().as_i64();
	host.send(seat, "break-next-profile", &[]).await.unwrap();
	command(&editor, 15, "setRoomProfile", &["conversation", "bot", "Lost once"]).await;
	assert!(
		environment::within(2_000, async {
			while host.send(seat, "profile-refusals", &[]).await.unwrap().as_i64() == refusals {
				environment::yield_turn().await;
			}
		})
		.await
		.is_some(),
		"the upstream must actually lose the profile change"
	);
	let resent = Argument::List(vec!["bot".into(), "Lost once".into(), 3i64.into()]);
	let delivered = deliver_until(host, callback, async || {
		host.send(seat, "last-profile", &[]).await.unwrap() == resent
	})
	.await;
	command(&editor, 16, "setRoomProfile", &["conversation", "", ""]).await;
	wait(live, host, seat, "", "", 4).await;
	delivered
}
/// Have the room deliver to the membership's inbox until `done`, and return
/// how many deliveries that took. The worker may still hold the released
/// change when the first delivery arrives.
async fn deliver_until(host: &Host, callback: &Ref, done: impl AsyncFn() -> bool) -> usize {
	let delivered = environment::within(2_000, async {
		let mut delivered = 0;
		while !done().await {
			host.send(callback, "notify", &[]).await.unwrap();
			delivered += 1;
			for _ in 0..4 {
				environment::yield_turn().await;
			}
		}
		delivered
	})
	.await;
	delivered.expect("no delivery sent the change again")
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

pub(super) async fn run(
	host: &Host,
	owner: &managed::Session<Platform>,
	workspace: &Workspace<Platform>,
	seat: &Ref,
	control: &Ref,
) {
	for (number, name, args, expected) in [
		(0, "setStanding", vec!["global away"], "global away"),
		(1, "setRoomStanding", vec!["conversation", "room away"], "room away"),
		(2, "setStanding", vec!["new global"], "room away"),
		(3, "setRoomStanding", vec!["conversation", ""], ""),
		(4, "setRoomStanding", vec!["conversation"], "new global"),
		(
			5,
			"setDirectoryStanding",
			vec!["directory", "directory away"],
			"directory away",
		),
		(6, "setDirectoryStanding", vec!["directory"], "new global"),
	] {
		command(workspace, number, name, &args).await;
		applied(host, seat, expected).await;
	}
	let count = host.send(seat, "standing-count", &[]).await.unwrap();
	// The owner-level standing test measures snapshot reuse directly. This
	// journey permits earlier receipt and content wakes to finish in any order.
	command(workspace, 7, "setDraft", &["conversation", "unrelated"]).await;
	assert_eq!(
		host.send(seat, "standing-count", &[]).await.unwrap(),
		count,
		"unrelated changes do not redispatch standing"
	);
	let mut intent = workspace.snapshot().await.unwrap().intent;
	publication_results::lifecycle(host, control, "pause").await;
	intent.standing = rooms_application::fields::Text::new("while source paused".into()).unwrap();
	owner.replace_workspace(&intent).await.unwrap();
	for _ in 0..8 {
		environment::yield_turn().await;
	}
	assert_eq!(host.send(seat, "standing-count", &[]).await.unwrap(), count);
	publication_results::lifecycle(host, control, "resume").await;
	applied(host, seat, "while source paused").await;
	command(workspace, 8, "setStanding", &[""]).await;
	applied(host, seat, "").await;
	command(workspace, 9, "setDraft", &["conversation", ""]).await;
	let before = host.send(seat, "standing-count", &[]).await.unwrap().as_i64().unwrap();
	host.send(seat, "refuse-next-standing", &[]).await.unwrap();
	command(workspace, 10, "setStanding", &["refused preference"]).await;
	assert!(
		environment::within(2_000, async {
			while host.send(seat, "standing-refusals", &[]).await.unwrap().as_i64() != Some(1) {
				environment::yield_turn().await;
			}
		})
		.await
		.is_some(),
		"the upstream must actually refuse before this recovery proof"
	);
	command(workspace, 11, "setStanding", &["latest preference"]).await;
	applied(host, seat, "latest preference").await;
	assert_eq!(
		host.send(seat, "standing-count", &[]).await.unwrap().as_i64(),
		Some(before + 1),
		"a refused preference cannot apply later before the newer intent"
	);
	command(workspace, 12, "setStanding", &[""]).await;
	applied(host, seat, "").await;
}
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

/// Holds the executor of the next standing change the membership sends. The
/// executor waits to start until the scenario lifts `platform.suspended`, so
/// the receipt reads running meanwhile.
pub(super) struct HoldStanding {
	pub inner: Box<dyn Content>,
	pub platform: Platform,
	pub armed: Rc<Cell<bool>>,
}
impl Content for HoldStanding {
	fn dependent_requirement(&self, input: Invocation<'_>) -> Result<Requirement> {
		self.inner.dependent_requirement(input)
	}
	fn requirement(&self, input: Invocation<'_>) -> Result<Requirement> {
		self.inner.requirement(input)
	}
	fn references(&self, input: Invocation<'_>) -> Result<Vec<loam::ReferenceRequest>> {
		self.inner.references(input)
	}
	fn invoke(&self, call: &mut Call<'_>, input: Invocation<'_>) -> Result<Argument> {
		let standing = input.verb == "command" && input.args.iter().any(|arg| arg.as_str() == Some("setRoomAway"));
		let reply = self.inner.invoke(call, input)?;
		if standing && self.armed.replace(false) {
			self.platform.suspended.set(true);
		}
		Ok(reply)
	}
}
/// Close the membership while its standing change waits to run. The close
/// returns without waiting for that executor. The ended worker's own task
/// then waits for the run to end at an unknown outcome and gives up the
/// paused receipt, so the session's request list keeps no place for it.
pub(super) async fn closed_while_running(
	workspace: &Workspace<Platform>,
	platform: &Platform,
	live: &mut managed::Membership<Platform>,
	armed: &Cell<bool>,
) {
	// Bounded waits run on a clock that stays put, so only the executor's
	// end lets the release finish.
	let clock = tokio::sync::watch::channel(0u64).0;
	*platform.clock_ms.borrow_mut() = Some(clock);
	armed.set(true);
	command(workspace, 40, "setStanding", &["closing"]).await;
	assert!(
		environment::within(2_000, async {
			while armed.get() {
				environment::yield_turn().await;
			}
		})
		.await
		.is_some(),
		"the membership did not send the standing change"
	);
	assert!(
		environment::within(2_000, async {
			while workspace.held_effects().await.unwrap().is_empty() {
				environment::yield_turn().await;
			}
		})
		.await
		.is_some(),
		"the standing change holds no place while it waits to run"
	);
	environment::within(2_000, live.close())
		.await
		.expect("closing the membership waited for its standing change")
		.unwrap();
	let expired = platform.expired_waits.get();
	platform.only.set(Some("EffectResult"));
	platform.expired.set(true);
	platform.suspended.set(false);
	assert!(
		environment::within(2_000, async {
			while platform.expired_waits.get() == expired {
				environment::yield_turn().await;
			}
		})
		.await
		.is_some(),
		"the held standing change never ran"
	);
	let released = environment::within(2_000, async {
		while !workspace.held_effects().await.unwrap().is_empty() {
			environment::yield_turn().await;
		}
	})
	.await;
	platform.expired.set(false);
	platform.only.set(None);
	*platform.clock_ms.borrow_mut() = None;
	assert!(
		released.is_some(),
		"the closed membership's standing change keeps a place: {:?}",
		workspace.held_effects().await
	);
}
