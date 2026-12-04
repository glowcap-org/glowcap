//! A line a view says with links reaches the room's other member with them,
//! through two real session processes and a Rooms server.
use super::attached::{first_directory, open_twice, until};
use super::session_rig::{Fixture, arrived, attach, host, run_within};
use super::*;
use rooms_application::room::links::{LineLink, LineLinks};
use rooms_platform::HostPlatform;
use rooms_services::session::attached::{EffectStatus, Notice, Said, View};
use serde_json::json;

const ROOM: &str = "attached-room";

#[test]
fn a_view_says_a_line_with_a_link_and_the_room_repeats_it() {
	let fixture = Fixture::start("attached-say-links", &["attached-one", "attached-two"], ROOM);
	let (one, two) = (&fixture.peers[0], &fixture.peers[1]);
	run_within(Duration::from_secs(60), async {
		let runtime = host().await;
		let view = attach(&runtime, &one.link).await;
		let room = fixture.room_id(0);
		let links =
			LineLinks::new([LineLink::new("transcript", "ocapn://abc.tcp-testing-only/s/one").unwrap()]).unwrap();
		let sent = view
			.say("attached-links-1", &room, Said::linking("a line with a link", &links))
			.await
			.unwrap();
		assert_eq!(sent.status, EffectStatus::Committed);
		let heard = arrived(&two.state, "a line with a link");
		assert_eq!(heard["event"]["notice"]["links"], serde_json::to_value(&links).unwrap());
		// A line without links says none.
		let sent = view
			.say("attached-links-2", &room, "a line without a link")
			.await
			.unwrap();
		assert_eq!(sent.status, EffectStatus::Committed);
		let heard = arrived(&two.state, "a line without a link");
		assert_eq!(heard["event"]["notice"]["links"], json!([]));
	});
}

/// Say a line with a link, look at it once it commits, keep it twice,
/// rewrite it, and read the peer's side: the number the keep answered is the
/// line the rewrite changed, and the link stayed.
async fn says_keeps_and_rewrites(view: &View<HostPlatform>, conversation: &str, peer: &std::path::Path, tag: &str) {
	let links = LineLinks::new([LineLink::new("transcript", "ocapn://abc.tcp-testing-only/s/one").unwrap()]).unwrap();
	let (operation, text, rewritten) = (
		format!("{tag}-say"),
		format!("{tag} working"),
		format!("{tag} answered"),
	);
	let base = view.revision().await.unwrap();
	let said_line = || Said::linking(&text, &links);
	assert_eq!(
		view.say_at(&operation, base, conversation, said_line()).await.unwrap(),
		EffectStatus::Committed
	);
	assert_eq!(
		view.observe_line(&operation, base, conversation, said_line())
			.await
			.unwrap(),
		EffectStatus::Committed
	);
	let kept = view
		.keep_line(&operation, base, conversation, said_line())
		.await
		.unwrap()
		.expect("a fresh receipt names its line");
	// A kept line is kept again as the same line, while its receipt is read.
	let again = view.keep_line(&operation, base, conversation, said_line()).await;
	assert_eq!(again.unwrap(), Some(kept));
	let heard = arrived(peer, &text);
	assert_eq!(heard["event"]["notice"]["links"], serde_json::to_value(&links).unwrap());
	let edit_base = view.revision().await.unwrap();
	let edit = [conversation.to_owned(), kept.to_string(), rewritten.clone()];
	let status = view
		.command(&format!("{tag}-edit"), edit_base, "editLine", &edit)
		.await
		.unwrap();
	assert_eq!(status, EffectStatus::Committed);
	let heard = arrived(peer, &rewritten);
	assert_eq!(heard["event"]["notice"]["links"], serde_json::to_value(&links).unwrap());
	let mut own = String::new();
	let line = until(view, &mut own, said_text(&rewritten)).await;
	assert!(matches!(line.notice, Notice::Line(line) if line.id == Some(kept)));
}

fn said_text(text: &str) -> impl Fn(&rooms_services::session::attached::Event) -> bool + '_ {
	move |event| matches!(&event.notice, Notice::Line(line) if line.text == text)
}

#[test]
fn a_line_with_a_link_is_kept_with_its_number_and_rewritten_in_a_room() {
	let fixture = Fixture::start("attached-rewrite-room", &["attached-one", "attached-two"], ROOM);
	let (one, two) = (&fixture.peers[0], &fixture.peers[1]);
	run_within(Duration::from_secs(60), async {
		let runtime = host().await;
		let view = attach(&runtime, &one.link).await;
		says_keeps_and_rewrites(&view, &fixture.room_id(0), &two.state, "room").await;
	});
}

#[test]
fn a_line_with_a_link_is_kept_with_its_number_and_rewritten_in_a_direct_conversation() {
	let fixture = Fixture::start("attached-rewrite-direct", &["attached-one", "attached-two"], ROOM);
	let (one, two) = (&fixture.peers[0], &fixture.peers[1]);
	run_within(Duration::from_secs(60), async {
		let runtime = host().await;
		let view = attach(&runtime, &one.link).await;
		let directory = first_directory(&view).await;
		let conversation = open_twice(&view, &directory, "rewrite-open", &two.state).await;
		says_keeps_and_rewrites(&view, &conversation, &two.state, "direct").await;
	});
}
