//! A session keeps sending direct lines however many it has sent. It keeps
//! the authority to edit the newest of them, and the oldest make room.
use super::attached::{first_directory, open_twice};
use super::session_rig::{Fixture, attach, host, run_within};
use rooms_application::content::session::custody::MAX_FIELDS_PER_ROLE;
use rooms_services::session::attached::EffectStatus;
use std::time::Duration;

#[test]
fn a_session_sends_more_direct_lines_than_it_keeps_to_edit() {
	let fixture = Fixture::start_serving(
		"direct-window",
		&["attached-one", "attached-two"],
		"window-room",
		&[],
		&["--admission-rates=message=4096/4096,message-bytes=67108864/67108864"],
	);
	let (one, two) = (&fixture.peers[0], &fixture.peers[1]);
	run_within(Duration::from_secs(300), async {
		let runtime = host().await;
		let view = attach(&runtime, &one.link).await;
		let directory = first_directory(&view).await;
		let conversation = open_twice(&view, &directory, "window-open", &two.state).await;
		let last = MAX_FIELDS_PER_ROLE + 4;
		let mut numbers = Vec::new();
		for sent in 0..=last {
			let (operation, text) = (format!("window-say-{sent}"), format!("direct line {sent}"));
			let base = view.revision().await.unwrap();
			let status = view.say_at(&operation, base, &conversation, text.as_str()).await;
			assert_eq!(status.unwrap(), EffectStatus::Committed, "line {sent}");
			// Keeping the line also frees its receipt place for the next.
			let kept = view.keep_line(&operation, base, &conversation, text.as_str()).await;
			numbers.push(kept.unwrap().expect("a fresh receipt names its line"));
		}
		let edit = |name: &'static str, number: u64| {
			let (view, conversation) = (&view, &conversation);
			async move {
				let base = view.revision().await.unwrap();
				let arguments = [conversation.clone(), number.to_string(), "rewritten".to_owned()];
				view.command(name, base, "editLine", &arguments).await
			}
		};
		assert_eq!(
			edit("window-edit-newest", numbers[last]).await.unwrap(),
			EffectStatus::Committed
		);
		assert_ne!(
			edit("window-edit-oldest", numbers[0]).await.ok(),
			Some(EffectStatus::Committed),
			"the oldest line stayed editable"
		);
	});
}
