//! A subagent's work shows in a transcript of its own under the turn's,
//! against the file-backed session.
use super::feed::{answered, calls, closed, entry_titles, hosted, hosts, lines, progress};
use super::rig::Rig;
use serde_json::{Value, json};

/// The calls that host or change an object, as the call and the object.
fn hosting_calls(rig: &Rig) -> Vec<(String, u64)> {
	calls(rig)
		.iter()
		.filter(|call| matches!(call["call"].as_str(), Some("host" | "open-under" | "change")))
		.map(|call| {
			(
				call["call"].as_str().unwrap().to_owned(),
				call["base"].as_u64().unwrap(),
			)
		})
		.collect()
}

#[test]
fn a_subagent_opens_under_the_turn_before_its_link_and_closes_with_its_answer() {
	let rig = hosts(Rig::driven("bot-feed-subagent"));
	let bot = rig.serve(json!({}), None);
	answered(&rig, "subagent:the answer");
	assert!(bot.stop().success(), "the bot exited with a failure");
	assert_eq!(lines(&rig), ["the answer"]);
	let order = hosting_calls(&rig);
	let opened = order
		.iter()
		.position(|(call, _)| call == "open-under")
		.expect("no subagent opened");
	let opened_as = order[opened].1;
	let link = hosted(&rig, 1)["entries"]
		.as_array()
		.unwrap()
		.iter()
		.position(|entry| entry["label"] == "subagent")
		.expect("no entry links the subagent");
	let linked = &hosted(&rig, 1)["entries"][link]["content"]["body"]["child"];
	assert_eq!(*linked, json!({ "kind": "transcript", "reference": 2 }));
	assert!(
		order[..opened]
			.iter()
			.all(|(call, object)| call != "change" || *object == 1),
		"nothing changes the subagent before it opens: {order:?}"
	);
	let subagent = hosted(&rig, opened_as);
	assert_eq!(subagent["head"]["producer"], "scout");
	assert_eq!(subagent["head"]["stop"], Value::Null);
	assert_eq!(
		entry_titles(&subagent),
		["find the loop", "peeking", "it is in retry.rs"]
	);
	assert_eq!(progress(&subagent), closed("done"));
	assert_eq!(progress(&hosted(&rig, 1)), closed("done"));
	assert!(!entry_titles(&hosted(&rig, 1)).contains(&"peeking".to_owned()));
}

#[test]
fn a_subagent_that_cannot_open_stops_the_feed_and_the_answer_still_lands() {
	let rig = hosts(Rig::driven("bot-feed-subagent-fails"));
	std::fs::write(rig.rooms.join("open-under-faults"), "unreachable\n").unwrap();
	let bot = rig.serve(json!({}), None);
	answered(&rig, "subagent:the answer");
	assert!(bot.stop().success());
	assert_eq!(lines(&rig), ["the answer"]);
	assert_eq!(progress(&hosted(&rig, 1)), closed("lost"));
	assert!(
		hosting_calls(&rig)
			.iter()
			.all(|(call, object)| call != "change" || *object == 1),
		"no change reaches a subagent that never opened"
	);
	assert!(
		!entry_titles(&hosted(&rig, 1)).contains(&"scout".to_owned()),
		"no entry links a subagent that never opened"
	);
}
