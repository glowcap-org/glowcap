//! What readers see and can do while the shared bot is busy.
use super::*;

#[test]
fn a_shared_bot_shows_queued_turns_and_can_stop_one_before_it_starts() {
	let rig = hosting("bot-feed-shared-wait");
	let bot = rig.serve(json!({"session-scope":["bot"]}), None);
	let workdir = rig.dir.join("agent-workspace");
	rig.direct(1, "c1", "wait-file:first reply");
	eventually("the first turn to start", || {
		workdir.join("waiting.marker").exists().then_some(())
	});

	let waiting = |conversation: &str, at: u64, number: u64, message: &str| {
		rig.direct(at, conversation, message);
		eventually("the queued turn to show why it is waiting", || {
			let transcript = transcripts(&rig).get(number as usize - 1).copied()?;
			// The stand-in logs the host call before publishing its transcript.
			if !rig.rooms.join(format!("hosted-{transcript}.json")).is_file() {
				return None;
			}
			let card = hosted(&rig, transcript);
			(progress(&card) == "waiting"
				&& entry_titles(&card)
					.iter()
					.any(|title| title == "Waiting for the agent to become available."))
			.then_some(transcript)
		})
	};
	let stopped = waiting("c2", 2, 2, "reply:should never run");
	let resumed = waiting("c3", 3, 3, "reply:queued reply");
	std::fs::write(
		rig.rooms.join("control-calls"),
		format!(
			"{stopped} 1 stop
"
		),
	)
	.unwrap();
	eventually("the queued stop to close its own turn", || {
		(progress(&hosted(&rig, stopped)) == closed("stopped")).then_some(())
	});
	assert_eq!(progress(&hosted(&rig, resumed)), "waiting");
	std::fs::write(workdir.join("release"), "").unwrap();
	rig.wait_for_cursor(3);
	eventually("the next queued turn to start and finish", || {
		(progress(&hosted(&rig, resumed)) == closed("done")).then_some(())
	});
	assert!(
		entry_titles(&hosted(&rig, resumed))
			.iter()
			.any(|title| title == "The agent is available and starting this turn.")
	);
	assert!(lines(&rig).iter().any(|line| line == "queued reply"));
	assert!(!lines(&rig).iter().any(|line| line == "should never run"));
	assert!(bot.stop().success());
}
