//! A subagent's transcript, on a real Rooms session. The asker follows the
//! turn's transcript, opens the subagent's from the entry that hands it the
//! task, and reads its steps and answer there.
use super::{
	captp::World,
	feed::transcript_links,
	rig::eventually,
	session_rig::{attach, host, run_within},
};
use glowcap::PendingWork;
use rooms_application::live::{
	following::Wanted,
	transcript::{self, Body, Content, Ending, Progress, Transcript},
};
use serde_json::json;
use std::time::Duration;

#[test]
fn a_subagents_transcript_opens_under_the_turns_and_holds_its_steps_and_answer() {
	let world = World::driven("bot-subagent-under");
	run_within(Duration::from_secs(90), async {
		let bot = world
			.rig
			.serve_linked(&world.fixture.peers[0].link, json!({"watch-detail": ["full"]}));
		world.dm("subagent:the answer");
		let link = eventually("the agent line with its link", || transcript_links(&world).pop());
		let page = host().await;
		let view = attach(&page, &world.fixture.peers[1].link).await;
		let wanted = Wanted::new(transcript::KIND, &link, "whole").unwrap();
		let hold = view.live_following(&wanted).await.unwrap();
		let (linked, parent) = loop {
			let Some(read) = hold.read().await.unwrap() else {
				continue;
			};
			let Some(copy) = read.copy else { continue };
			let shown = serde_json::from_slice::<Transcript>(&copy.state).unwrap();
			let linked = shown.entries().iter().find_map(|entry| match &entry.content {
				Content::Body(Body::Child(linked)) => Some(linked.clone()),
				_ => None,
			});
			if let Some(linked) = linked {
				break (linked, read.children.unwrap());
			}
		};
		assert_eq!(linked.kind.as_str(), transcript::KIND);
		let subagent = view
			.live_child(
				&wanted.clone().under(linked.reference, transcript::KIND).unwrap(),
				parent,
				false,
			)
			.await
			.unwrap();
		let shown = loop {
			let copy = subagent.read().await.unwrap().and_then(|read| read.copy);
			let Some(copy) = copy else { continue };
			let shown = serde_json::from_slice::<Transcript>(&copy.state).unwrap();
			if shown.head().progress == Progress::Closed(Ending::Done) {
				break shown;
			}
		};
		assert_eq!(shown.head().producer, "scout");
		assert!(shown.head().stop.is_none(), "stopping a subagent is stopping the turn");
		let titles: Vec<_> = shown.entries().iter().map(|entry| entry.title.as_str()).collect();
		assert_eq!(titles, ["find the loop", "peeking", "it is in retry.rs"]);
		subagent.release().await.unwrap();
		hold.release().await.unwrap();
		drop(view);
		page.close(PendingWork::Cancel).await.unwrap();
		world.stopped(bot);
	});
	world.finish();
}
