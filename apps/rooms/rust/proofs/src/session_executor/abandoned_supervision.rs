//! A session closes only after every callback it handed out has retired,
//! including those of an observer and a room supervisor dropped while the
//! platform holds their work.
use super::*;
use rooms_glowcap::client::workspace::Workspace;

/// Drop a workspace observer and a room supervisor while the platform is
/// suspended. The session refuses to close until both retire, and closes once
/// the platform resumes.
pub(super) async fn run(host: &Host, owner: &managed::Session<Platform>, source: &Ref, platform: &Platform) {
	let workspace = Workspace::local(host.clone(), platform.clone(), source.clone());
	let latest = workspace.snapshot().await.unwrap();
	let session::workspace::Conversation::Room(row) = &latest.intent.conversations.as_slice()[1] else {
		unreachable!()
	};
	platform.suspended.set(true);
	let abandoned_observer = owner
		.supervise_workspace(
			source,
			"ocapn://member.id",
			realization::Entropy::seeded(500),
			managed::MembershipKinds::ALL,
			|_| Box::new(|_| Ok(Argument::Void)),
			|_| {},
		)
		.unwrap();
	drop(abandoned_observer);
	let abandoned = owner
		.supervise_room(row, &latest.intent, &mut realization::Entropy::new(), |_, _| Ok(()))
		.await
		.unwrap();
	drop(abandoned);
	assert!(
		owner.close().await.is_err(),
		"session waits for actual callback retirement"
	);
	platform.suspended.set(false);
	while owner.close().await.is_err() {
		environment::yield_turn().await;
	}
}
