//! A kept managed-room bootstrap answers its authorities again only while the
//! record it issued under stands: an operator's manager revocation, room link
//! revocation, or forget ends it. Before its first answer it has issued
//! nothing, so it answers as a fresh open by the same recovery key does.
use super::*;
use rooms_application::{
	directory::creation::{self, RecoveryKey},
	room::policy::RoomPolicy,
};
use rooms_glowcap::client::{Client, directory::Directory};

#[tokio::test]
async fn a_kept_bootstrap_answers_again_until_the_operator_changes_its_record() {
	rooms_testing::local_set::run_within(Duration::from_secs(30), scenario()).await;
}

async fn scenario() {
	let temp = Scratch::create("server");
	let running = start_with(temp.to_path_buf(), tcp(), Asked::parse("operator").unwrap()).await;
	let swiss = running.capabilities[0].swiss.clone();
	let runtime = runtime().await;
	let dial = glowcap::parse_locator(&running.location).unwrap();
	let session = runtime.connect(&dial, ConnectOptions::default()).await.unwrap();
	let op = session.fetch(&swiss).await.unwrap();
	let directory = Directory::fetch(Client::new(session.borrowed(), rooms_platform::HostPlatform))
		.await
		.unwrap();
	let mut entropy = 50;
	let mut opened = async |name: &str| {
		entropy += 1;
		let [visibility, entry, speaking] = RoomPolicy::Open.modes();
		let key = RecoveryKey::from_entropy([entropy; 16]);
		let reply = session
			.send(
				directory.reference(),
				creation::OPEN_MANAGED,
				&[
					name.into(),
					visibility.into(),
					entry.into(),
					speaking.into(),
					key.as_str().into(),
				],
			)
			.await
			.unwrap();
		let Argument::List(pair) = reply else {
			panic!("a room and its bootstrap, not {reply:?}")
		};
		let Some(Argument::Reference(bootstrap)) = pair.into_iter().nth(1) else {
			panic!("the bootstrap is a capability")
		};
		(bootstrap, [Argument::String(key.as_str().into())])
	};
	// Asked first after its room was forgotten, a handle has issued nothing
	// for the forget to end, so it answers as a fresh open's handle does.
	let (late, id) = opened("Late").await;
	session.send(&op, "forgetRoom", &id).await.unwrap();
	let late = session.send(&late, creation::AUTHORITIES, &[]).await.unwrap();
	let (fresh, _) = opened("Fresh").await;
	let fresh = session.send(&fresh, creation::AUTHORITIES, &[]).await.unwrap();
	let shape = |answer: &Argument| match answer {
		Argument::List(items) => items.len(),
		other => panic!("authorities are a list, not {other:?}"),
	};
	assert_eq!(shape(&late), shape(&fresh));
	let mut kept = async |name: &str| {
		let (bootstrap, id) = opened(name).await;
		let first = session.send(&bootstrap, creation::AUTHORITIES, &[]).await.unwrap();
		let again = session.send(&bootstrap, creation::AUTHORITIES, &[]).await.unwrap();
		assert_eq!(first, again, "an unchanged record answers the same authorities");
		(bootstrap, id)
	};
	let mut answers = Vec::new();
	for (name, verb) in [
		("Revoked", "revokeManager"),
		("Unlinked", "revokeRoomLink"),
		("Forgotten", "forgetRoom"),
	] {
		let (bootstrap, id) = kept(name).await;
		session.send(&op, verb, &id).await.unwrap();
		let answer = session.send(&bootstrap, creation::AUTHORITIES, &[]).await;
		answers.push((verb, answer.map_err(|error| error.to_string())));
	}
	for (verb, answer) in answers {
		assert!(
			answer
				.as_ref()
				.is_err_and(|error| error.contains("this room manager capability was revoked")),
			"after {verb} the kept bootstrap answered {answer:?}"
		);
	}
	session.close(PendingWork::Cancel).await.unwrap();
	running.stop.send(()).unwrap();
	running.task.await.unwrap().unwrap();
	runtime.close(PendingWork::Cancel).await.unwrap();
}
