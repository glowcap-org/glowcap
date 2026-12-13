//! The operator's reference: with its first turn the bot opens one object of
//! the `bot` kind, shares it by its secret at full detail with operate, and
//! writes the link to `operator.link` for its operator alone.
//! The object lists each turn's transcript while the turn is open, and closes
//! and is withdrawn when the bot stops. A restarted bot shares its new object
//! under the same link, and deleting the secret gives a new one.
use super::feed::{hosting, lines, transcripts};
use super::rig::Rig;
use serde_json::{Value, json};
use std::os::unix::fs::PermissionsExt;

/// The calls about the operator's reference each start opened, in order, as
/// the call and what it said.
fn about_operator(rig: &Rig) -> Vec<Vec<(String, String)>> {
	let all = rig.calls();
	let opened = all
		.iter()
		.filter(|call| call["call"] == "open" && call["text"] == "bot")
		.map(|call| call["base"].clone());
	let hosting = |call: &Value| {
		matches!(
			call["call"].as_str(),
			Some("open" | "share" | "link" | "change" | "withdraw")
		)
	};
	opened
		.map(|object| {
			let about = all.iter().filter(|call| hosting(call) && call["base"] == object);
			about
				.map(|call| {
					(
						call["call"].as_str().unwrap().to_owned(),
						call["text"].as_str().unwrap().to_owned(),
					)
				})
				.collect()
		})
		.collect()
}

fn link(rig: &Rig) -> String {
	let path = rig.dir.join("operator.link");
	let mode = std::fs::metadata(&path).unwrap().permissions().mode();
	assert_eq!(mode & 0o077, 0, "only the operator reads the link: {mode:o}");
	std::fs::read_to_string(path).unwrap()
}

fn turn(rig: &Rig, cursor: u64, text: &str) {
	let bot = rig.serve(json!({}), None);
	rig.direct(cursor, "c1", text);
	rig.wait_for_cursor(cursor);
	assert!(bot.stop().success(), "the bot exited with a failure");
}

#[test]
fn the_operator_reference_lists_each_open_turn_and_keeps_its_link_across_restarts() {
	let rig = hosting("bot-operator");
	turn(&rig, 1, "steps:the answer");
	let first = link(&rig);
	let [calls] = &about_operator(&rig)[..] else {
		panic!("one start opens one reference: {:?}", about_operator(&rig));
	};
	let names: Vec<&str> = calls.iter().map(|(call, _)| call.as_str()).collect();
	assert_eq!(
		names,
		["open", "share", "link", "change", "change", "change", "withdraw"]
	);
	let said = |at: usize| calls[at].1.as_str();
	assert_eq!(said(0), "bot");
	assert!(
		said(1).starts_with("bot detail=Full") && said(1).ends_with(" named"),
		"{}",
		said(1)
	);
	assert!(said(1).contains("operate"), "{}", said(1));
	let transcript = transcripts(&rig)[0];
	assert!(
		said(2).ends_with(&format!("number=1 target={transcript}")),
		"{}",
		said(2)
	);
	assert_eq!(
		said(3),
		json!({"turn": {"kind": "transcript", "reference": 1}}).to_string()
	);
	assert_eq!(said(4), json!({"done": 1}).to_string());
	assert_eq!(said(5), json!({"end": "closed"}).to_string());

	turn(&rig, 2, "steps:again");
	assert_eq!(about_operator(&rig).len(), 2, "each start opens its own reference");
	assert_eq!(link(&rig), first, "a restarted bot keeps its link");

	std::fs::remove_file(rig.dir.join("operator.secret")).unwrap();
	turn(&rig, 3, "steps:once more");
	assert_ne!(link(&rig), first, "a new secret gives a new link");
}

#[test]
fn a_turn_goes_on_when_its_reference_cannot_be_shared() {
	let rig = hosting("bot-operator-unshared");
	std::fs::write(rig.rooms.join("bot-share-faults"), "unreachable\n").unwrap();
	turn(&rig, 1, "steps:the answer");
	assert_eq!(lines(&rig), ["the answer"]);
	let names: Vec<String> = about_operator(&rig)[0].iter().map(|(call, _)| call.clone()).collect();
	assert_eq!(
		names,
		["open", "share", "withdraw"],
		"an unshared reference is withdrawn"
	);
	assert!(!rig.dir.join("operator.link").exists());
	assert!(rig.log().contains("the operator's reference does not open"));
}

#[test]
fn the_shared_agent_answers_while_its_operator_reference_is_stalled() {
	let rig = hosting("bot-shared-operator-stalled");
	std::fs::write(rig.rooms.join("bot-share-faults"), "stall\n").unwrap();
	let bot = rig.serve(json!({"session-scope": ["bot"], "deadline": ["2"]}), None);

	rig.direct(1, "c1", "reply:the shared agent answered");
	rig.wait_for_cursor(1);
	assert_eq!(lines(&rig), ["the shared agent answered"]);
	assert!(
		about_operator(&rig).iter().flatten().any(|(call, _)| call == "share"),
		"the optional publication was attempted"
	);
	assert!(bot.stop().success());
}

#[test]
fn a_shared_turn_answers_when_its_transcript_host_stalls() {
	let rig = hosting("bot-shared-stalled-transcript");
	std::fs::write(rig.rooms.join("host-faults"), "stall\n").unwrap();
	let bot = rig.serve(json!({"session-scope": ["bot"], "deadline": ["3"]}), None);

	rig.direct(1, "c1", "reply:the shared agent answered without a transcript");
	rig.wait_for_cursor(1);
	assert_eq!(lines(&rig), ["the shared agent answered without a transcript"]);
	assert!(
		rig.log()
			.contains("the session did not confirm hosting the turn's transcript in time")
	);
	assert!(bot.stop().success());
}
