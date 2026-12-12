use super::{acp, eventually, hosted, hosting, lines, threads, withdrawn};
use serde_json::json;

#[test]
fn a_shared_agent_replaces_its_oldest_idle_view_and_keeps_the_turn_history() {
	let rig = hosting("bot-shared-thread-view-budget");
	let mut flags = acp();
	flags["session-scope"] = json!(["bot"]);
	let bot = rig.serve(flags, None);
	let send = |seq: u64, room: &str| {
		rig.room(seq, room, &format!("reply:reply {seq}"), true);
		rig.wait_for_cursor(seq);
		assert!(lines(&rig).contains(&format!("reply {seq}")));
		eventually("the room's session to list the turn", || {
			let handle = *threads(&rig).get(usize::try_from(seq - 1).unwrap())?;
			if !rig.rooms.join(format!("hosted-{handle}.json")).is_file() {
				return None;
			}
			let view = hosted(&rig, handle);
			(view["status"] == "open" && view["turns"].as_array()?.len() == 1).then_some(handle)
		})
	};
	const STANDING: u64 = 32;
	let oldest = send(1, "room-1");
	for n in 2..=STANDING {
		send(n, &format!("room-{n}"));
	}
	assert_eq!(threads(&rig).len() as u64, STANDING);
	let first_turns = hosted(&rig, oldest)["turns"].clone();

	let fresh = send(STANDING + 1, "new-room");
	let archived = hosted(&rig, oldest);
	assert_eq!(archived["status"], "closed");
	assert_eq!(archived["control"], json!(null));
	assert_eq!(archived["turns"], first_turns);
	assert!(!withdrawn(&rig, oldest));

	let replacement = send(STANDING + 2, "room-1");
	assert_ne!(replacement, oldest);
	assert_ne!(replacement, fresh);
	assert_eq!(threads(&rig).len() as u64, STANDING + 2);
	let standing = threads(&rig)
		.into_iter()
		.filter(|handle| hosted(&rig, *handle)["status"] == "open")
		.count();
	assert_eq!(standing as u64, STANDING);
	assert_eq!(hosted(&rig, oldest)["turns"], first_turns);
	assert!(bot.stop().success());
}
