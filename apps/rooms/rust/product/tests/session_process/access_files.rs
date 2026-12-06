//! Opening the files members attach is a permission of its own, which no
//! rights value includes. An access the terminal issues as a deployment issues
//! its bot's, with `--allow=readFile`, opens a file another member posted. One
//! issued with the collaborator rights alone is refused by the view before it
//! asks, and the session refuses the same read when asked directly.
use super::access::access;
use super::attached::{said, until};
use super::session_rig::{Fixture, attach, host, run_within};
use glowcap::{CaptpVersion, ConnectOptions, PendingWork};
use rooms_application::room::place::Place;
use rooms_glowcap::client::{Client, workspace::Workspace};
use rooms_platform::HostPlatform;
use rooms_services::session::attached::{Error, Files, Outgoing};
use serde_json::json;
use std::time::Duration;

#[test]
fn only_an_access_issued_to_read_files_opens_what_a_member_attached() {
	let fixture = Fixture::start("access-files", &["files-one", "files-two"], "files-room");
	let (one, two) = (&fixture.peers[0], &fixture.peers[1]);
	let issue = |id: &str, allow: &[&str]| {
		access(
			&one.state,
			"issue",
			json!({"id": [id], "label": [id], "rights": ["collaborator"], "allow": allow}),
		)
	};
	let bot = issue("deployment-bot", &["readFile"]);
	assert_eq!(
		bot["rights"],
		json!(["readFile", "observeWorkspace", "interactWorkspace"])
	);
	let plain = issue("plain-bot", &[]);
	assert_eq!(plain["rights"], json!(["observeWorkspace", "interactWorkspace"]));
	let original = fixture.temp.join("note.txt");
	std::fs::write(&original, b"a file a member attached").unwrap();
	let received = fixture.temp.join("received");
	std::fs::create_dir(&received).unwrap();
	run_within(Duration::from_secs(60), async {
		let runtime = host().await;
		let member = attach(&runtime, &two.link).await;
		let posted = member
			.send_files(
				"access-files-1",
				&fixture.room_id(1),
				Place::Main,
				"with a file",
				&[Outgoing::open(&original).unwrap()],
				60_000,
			)
			.await
			.unwrap();
		assert_eq!(posted.files, Files::Complete);
		let attached = |event: &rooms_services::session::attached::Event| {
			said("with a file")(event) && !event.attachments.is_empty()
		};
		// A Host keeps one connection to a session, so each access dials from
		// a Host of its own.
		let bot_host = host().await;
		let view = attach(&bot_host, bot["link"].as_str().unwrap()).await;
		let event = until(&view, &mut String::new(), attached).await;
		let opened = received.join("opened.txt");
		view.fetch(&event.attachments[0], &opened, std::future::pending())
			.await
			.unwrap();
		assert_eq!(std::fs::read(&opened).unwrap(), std::fs::read(&original).unwrap());
		let link = plain["link"].as_str().unwrap();
		let plain_host = host().await;
		let view = attach(&plain_host, link).await;
		let event = until(&view, &mut String::new(), attached).await;
		let refused = received.join("refused.txt");
		let fetched = view
			.fetch(&event.attachments[0], &refused, std::future::pending())
			.await;
		assert!(matches!(fetched, Err(Error::CannotOpenFiles)), "{fetched:?}");
		assert!(!refused.exists(), "a refused fetch left a file");
		// The session gives the collaborator access no reader for the file.
		let parsed = glowcap::parse_sturdyref(link, CaptpVersion::V1_0).unwrap();
		let asking = host().await;
		let connection = asking
			.connect(&parsed.locator, ConnectOptions::default())
			.await
			.unwrap();
		let reference = connection
			.fetch(std::str::from_utf8(&parsed.swissnum).unwrap())
			.await
			.unwrap();
		let workspace = Workspace::new(Client::new(connection, HostPlatform), reference);
		let file = &event.attachments[0];
		let asked = workspace.activity_file(&file.token, file.index).await;
		let denied = asked.as_ref().err().map(ToString::to_string).unwrap_or_default();
		assert!(denied.contains("Denied"), "the session opened the file: {denied:?}");
		for held in [runtime, bot_host, plain_host, asking] {
			held.close(PendingWork::Cancel).await.unwrap();
		}
	});
	fixture.finish();
}
