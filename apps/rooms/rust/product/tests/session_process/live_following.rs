//! A view follows a transcript through its own session, over TCP, while a
//! process hosts it in another. The session keeps nothing it followed, so
//! one that starts again follows from a fresh snapshot the next time a view
//! asks.
use super::session_rig::{Fixture, attach, free_port, host, run_within};
use super::*;
use glowcap::{Argument, CaptpVersion, PendingWork};
use rooms_application::{
	content::session::{Preset, Terms},
	live::{
		Controls, Detail, Share,
		following::Wanted,
		transcript::{self, Change, Head, Progress, Transcript},
	},
};
use rooms_platform::HostPlatform;
use rooms_services::session::attached::Grants;

/// A page attaches to its session over `access`, follows what it wants,
/// and reads until its copy is titled `title`. It answers the revision it
/// read and leaves.
async fn shows(access: &str, wanted: &Wanted, title: &str) -> u64 {
	let page = host().await;
	let view = attach(&page, access).await;
	let hold = view.live_following(wanted).await.unwrap();
	let revision = loop {
		let Some(read) = hold.read().await.unwrap() else {
			continue;
		};
		assert_eq!(read.stopped, None);
		let Some(copy) = read.copy else {
			continue;
		};
		let shown = serde_json::from_slice::<Transcript>(&copy.state).unwrap();
		if shown.head().title == title {
			break copy.revision;
		}
	};
	hold.release().await.unwrap();
	drop(view);
	page.close(PendingWork::Cancel).await.unwrap();
	revision
}

#[test]
fn a_view_follows_a_transcript_from_a_fresh_snapshot_after_its_session_restarts() {
	let nicks = ["follow-host", "follow-reader"];
	let mut fixture = Fixture::start_on("live-following", &nicks, "follow-room", &[0, free_port()]);
	run_within(Duration::from_secs(60), async {
		let issuer = host().await;
		let issue = async |peer: usize, label: &str, preset: Preset| {
			let management = fixture.peers[peer].state.join("management.sturdyref");
			let management = std::fs::read_to_string(management).unwrap();
			let grants = Grants::attach(&issuer, HostPlatform, &management).await.unwrap();
			let terms = Terms::new(preset.values()).unwrap();
			grants.issue(label, &terms).await.unwrap().link
		};
		let harness = issue(0, "the harness", Preset::Collaborator).await;
		// Seeing the workspace is all a view needs to follow what a line links.
		let page = issue(1, "the page", Preset::Observer).await;

		let process = host().await;
		let view = attach(&process, &harness).await;
		let inbox = process.host().spawn(|_, _| Ok(Argument::Void)).unwrap();
		let hosting = view.live_hosting(&inbox).await.unwrap();
		let head = Head {
			title: "fix the flaky test".into(),
			producer: "builder".into(),
			progress: Progress::Working,
			stop: None,
			room_askers: Vec::new(),
			within: None,
		};
		let turn = hosting.open(&Transcript::new(head).unwrap(), None).await.unwrap();
		let shown = Share {
			detail: Detail::Full,
			controls: Controls::new([]).unwrap(),
		};
		let (_, name) = hosting.share(turn, shown, None).await.unwrap();
		let locator = glowcap::parse_sturdyref(&harness, CaptpVersion::V1_0).unwrap().locator;
		let link = glowcap::format_sturdyref(&locator, name.as_bytes(), CaptpVersion::V1_0).unwrap();
		let wanted = Wanted::new(transcript::KIND, &link, "brief").unwrap();
		assert_eq!(shows(&page, &wanted, "fix the flaky test").await, 0);

		fixture.peers[1].restart();
		let retitle = Change::Title("fix it twice".into());
		hosting.change::<Transcript>(turn, &retitle).await.unwrap();
		assert_eq!(shows(&page, &wanted, "fix it twice").await, 1);

		drop((hosting, view, inbox));
		process.close(PendingWork::Cancel).await.unwrap();
		issuer.close(PendingWork::Cancel).await.unwrap();
	});
	fixture.finish();
}
