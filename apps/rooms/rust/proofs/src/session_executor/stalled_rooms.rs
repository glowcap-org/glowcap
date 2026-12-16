//! Rooms that stop answering leave what the person starts a place in the
//! session's request list: while their standing changes wait, which hold at
//! most half of it, and once those changes read unknown, which hold none.
use super::*;
use rooms_application::content::session::workspace;
use rooms_glowcap::client::workspace::Workspace;
use tokio::sync::watch;

/// Eight joined rooms, one for each of the session's request places, take a
/// standing change that stalls with no deadline passing. Their memberships
/// send at most half at once, so a post is admitted and a ninth room joins
/// while they wait, and the rest are sent as those settle. A second change
/// then has every observation
/// expire. Each membership gives its receipt back once the outcome reads
/// unknown. With no delivery from those rooms and no retry, time past every
/// retry window sends them nothing more, and a post is admitted.
pub(super) async fn run(
	host: &Host,
	owner: &managed::Session<Platform>,
	source: &Ref,
	platform: &Platform,
	joins: &Cell<usize>,
) {
	let workspace = Workspace::local(host.clone(), platform.clone(), source.clone());
	let mut intent = workspace.snapshot().await.unwrap().intent;
	let workspace::Conversation::Room(model) = intent.conversations.as_slice()[0].clone() else {
		unreachable!()
	};
	for id in ["room-6", "room-7", "room-8"] {
		let mut room = model.clone();
		room.id = rooms_application::fields::Text::new(id.into()).unwrap();
		intent
			.conversations
			.try_push(workspace::Conversation::Room(room))
			.unwrap();
	}
	let mut rooms = 0;
	for row in intent.conversations.as_mut_slice() {
		if let workspace::Conversation::Room(room) = row {
			room.retire_connection();
			room.reconnect = workspace::Reconnect::Requested;
			rooms += 1;
		}
	}
	assert_eq!(rooms, custody::MAX_EFFECTS);
	owner.replace_workspace(&intent).await.unwrap();
	let prior = joins.get();
	let (reports, mut reported) = watch::channel((0, 0));
	let mut activity = owner
		.supervise_workspace(
			source,
			"ocapn://member.id",
			realization::Entropy::seeded(700),
			managed::MembershipKinds::ROOMS,
			|_| Box::new(|_| Ok(Argument::Void)),
			move |report| {
				let report = report.expect("workspace activity admission");
				reports.send_replace((report.ready, report.failures.len()));
			},
		)
		.unwrap();
	assert!(
		environment::within(5_000, reported.wait_for(|now| *now == (custody::MAX_EFFECTS, 0)))
			.await
			.is_some(),
		"rooms did not join: {:?}",
		reported.borrow()
	);
	assert_eq!(joins.get(), prior + custody::MAX_EFFECTS);
	// Every other bounded wait runs on a clock this scenario moves, so a
	// timed resend would fire when it passes every retry window.
	let clock = watch::channel(0u64).0;
	*platform.clock_ms.borrow_mut() = Some(clock.clone());
	platform.only.set(Some("EffectResult"));
	waiting(&workspace, owner, platform, (&mut reported, joins)).await;
	platform.expired.set(true);
	let expired = platform.expired_waits.get();
	super::membership_standing::command(&workspace, 50, "setStanding", &["stalled"]).await;
	assert!(
		environment::within(5_000, async {
			while platform.expired_waits.get() < expired + custody::MAX_EFFECTS
				|| !workspace.held_effects().await.unwrap().is_empty()
			{
				environment::yield_turn().await;
			}
		})
		.await
		.is_some(),
		"{} standing changes expired and {:?} stay held",
		platform.expired_waits.get() - expired,
		workspace.held_effects().await
	);
	let sent = platform.expired_waits.get();
	// The session's own requests are answered before time passes, as they are
	// within moments. A request still in flight would end unanswered.
	assert!(
		environment::within(5_000, async {
			while platform.clock_requests.get() > 0 {
				environment::yield_turn().await;
			}
		})
		.await
		.is_some(),
		"{} requests stay in flight",
		platform.clock_requests.get()
	);
	clock.send_replace(600_000);
	assert!(
		environment::stays_still(|| platform.expired_waits.get() != sent).await,
		"a room that stays silent is sent nothing more"
	);
	let post = super::standing_losses::post(&workspace, "stalled-rooms-post")
		.await
		.expect("silent rooms kept the request list full");
	assert_eq!(
		post.release().await.unwrap(),
		rooms_glowcap::client::workspace::Release::Released
	);
	platform.expired.set(false);
	platform.only.set(None);
	*platform.clock_ms.borrow_mut() = None;
	activity.close().await.unwrap();
	assert_eq!(workspace.held_effects().await.unwrap(), Vec::<String>::new());
}

/// The memberships' share of the session's request places: half, so the
/// person's posts and own changes always find one.
const MEMBERSHIP_PLACES: usize = custody::MAX_EFFECTS / 2;

/// A standing change to every room stalls with no deadline passing. A post is
/// admitted meanwhile, and a ninth room joins at once, because a join takes
/// its place from the person's side. Once the stall lifts, every room is sent
/// the change and nothing stays held.
async fn waiting(
	workspace: &Workspace<Platform>,
	owner: &managed::Session<Platform>,
	platform: &Platform,
	(reported, joins): (&mut watch::Receiver<(usize, usize)>, &Cell<usize>),
) {
	let started = platform.named_waits.get();
	platform.stalling.set(MEMBERSHIP_PLACES);
	platform.stalled.set(true);
	super::membership_standing::command(workspace, 49, "setStanding", &["waiting"]).await;
	let sent = || platform.named_waits.get() - started;
	assert!(
		environment::within(5_000, async {
			while sent() < MEMBERSHIP_PLACES {
				environment::yield_turn().await;
			}
		})
		.await
		.is_some(),
		"{} standing changes were sent",
		sent()
	);
	// Every membership runs on this thread, so a quarter second lets each
	// send whatever it may.
	let more = environment::within(250, async {
		while sent() == MEMBERSHIP_PLACES {
			environment::yield_turn().await;
		}
	});
	assert!(more.await.is_none(), "{} standing changes wait at once", sent());
	let post = super::standing_losses::post(workspace, "waiting-rooms-post")
		.await
		.expect("rooms waiting on their standing kept the request list full");
	let mut intent = workspace.snapshot().await.unwrap().intent;
	let mut room = intent
		.conversations
		.as_slice()
		.iter()
		.find_map(|row| match row {
			workspace::Conversation::Room(room) => Some(room.clone()),
			_ => None,
		})
		.unwrap();
	room.id = rooms_application::fields::Text::new("room-9".into()).unwrap();
	room.retire_connection();
	room.reconnect = workspace::Reconnect::Requested;
	intent
		.conversations
		.try_push(workspace::Conversation::Room(room))
		.unwrap();
	let prior = joins.get();
	owner.replace_workspace(&intent).await.unwrap();
	assert!(
		environment::within(2_000, reported.wait_for(|now| now.0 == custody::MAX_EFFECTS + 1))
			.await
			.is_some(),
		"a join waited behind stalled standing changes: {:?}",
		*reported.borrow()
	);
	assert_eq!(joins.get(), prior + 1);
	platform.stalled.set(false);
	// The post's and the join's observations, and the ninth room's standing,
	// are the named waits past one per stalled room.
	let every = custody::MAX_EFFECTS + 3;
	assert!(
		environment::within(5_000, async {
			while sent() < every || !workspace.held_effects().await.unwrap().is_empty() {
				environment::yield_turn().await;
			}
		})
		.await
		.is_some(),
		"{} of {every} requests were sent and {:?} stay held",
		sent(),
		workspace.held_effects().await
	);
	drop(post);
}
