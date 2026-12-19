//! Rooms that stop answering hold no place in the session's request list
//! once their standing changes read unknown, so a person's post is admitted.
use super::*;
use rooms_application::content::session::workspace;
use rooms_glowcap::client::workspace::Workspace;
use tokio::sync::watch;

/// Eight joined rooms take a standing change whose every observation
/// expires, which fills the session's eight request places. Each membership
/// gives its receipt back once the outcome reads unknown. With no delivery
/// from those rooms and no retry, time past every retry window sends them
/// nothing more, and a post is admitted.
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
	for id in ["room-2", "room-3", "room-4", "room-5", "room-6", "room-7", "room-8"] {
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
	let post = super::membership_standing::post(&workspace, "stalled-rooms-post")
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
