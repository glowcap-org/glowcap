//! A file sent in a direct conversation belongs to the person it was sent to.
//! The session copies a file another process serves, so the copy is still read
//! after that process has left and the access it sent through is revoked.
use super::attached::{first_directory, said, until};
use super::session_rig::{Fixture, attach, host, run_within, wait_for_return_route, wait_for_room_seat};
use glowcap::PendingWork;
use rooms_application::{
	content::session::{Preset, Terms},
	room::place::Place,
};
use rooms_platform::HostPlatform;
use rooms_services::session::attached::{Files, Grants, Opened, Outgoing, Reach};
use std::time::Duration;

#[test]
fn a_direct_file_is_read_after_the_access_that_sent_it_is_revoked() {
	let fixture = Fixture::start("direct-copy", &["copy-one", "copy-two"], "copy-room");
	let (one, two) = (&fixture.peers[0], &fixture.peers[1]);
	// More than one read of the source.
	let content: Vec<u8> = (0..150_000usize).map(|at| (at % 251) as u8).collect();
	let original = fixture.temp.join("picture.bin");
	std::fs::write(&original, &content).unwrap();
	let opened = fixture.temp.join("opened.bin");
	run_within(Duration::from_secs(60), async {
		let management = std::fs::read_to_string(one.state.join("management.sturdyref")).unwrap();
		let issuer = host().await;
		let grants = Grants::attach(&issuer, HostPlatform, &management).await.unwrap();
		let terms = Terms::new(Preset::Collaborator.values()).unwrap();
		let issued = grants.issue("the sender", &terms).await.unwrap();
		let sender = host().await;
		let asking = attach(&sender, &issued.link).await;
		let peer = host().await;
		let answering = attach(&peer, &two.link).await;
		wait_for_room_seat(&asking, &fixture.room_id(0)).await;
		let directory = first_directory(&asking).await;
		let Reach::Introduce(intro) = asking
			.reach_direct(&asking.snapshot().await.unwrap(), &directory, "copy-two")
			.await
			.unwrap()
		else {
			panic!("a fresh peer requires introduction");
		};
		let Opened::Opened { conversation, .. } = asking.introduce("copy-dm", None, &intro).await.unwrap() else {
			panic!("the introduction did not install the direct route");
		};
		wait_for_return_route(&two.state, "copy-dm");
		let sent = asking
			.send_files(
				"copy-send",
				&conversation,
				Place::Main,
				"with a file",
				&[Outgoing::open(&original).unwrap()],
				60_000,
			)
			.await
			.unwrap();
		assert_eq!(sent.files, Files::Complete);
		drop(asking);
		sender.close(PendingWork::Cancel).await.unwrap();
		grants.revoke(&issued.name).await.unwrap();
		let event = until(&answering, &mut String::new(), |event| {
			said("with a file")(event) && !event.attachments.is_empty()
		})
		.await;
		answering
			.fetch(&event.attachments[0], &opened, std::future::pending())
			.await
			.unwrap();
		assert_eq!(std::fs::read(&opened).unwrap(), content);
		for held in [issuer, peer] {
			held.close(PendingWork::Cancel).await.unwrap();
		}
	});
	fixture.finish();
}
