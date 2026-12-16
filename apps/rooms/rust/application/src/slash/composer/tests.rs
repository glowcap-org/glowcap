use super::*;
use crate::room::{audience::Audience, mentions::Mentions};
use alloc::{vec, vec::Vec};
use serde_json::{Value, json};

fn form(body: &str) -> Value {
	json!({
		"text":body, "place":"room", "you":"Author", "away":false, "canPostFiles":true,
		"files":[], "keeping":false, "audience":["Renée","Reviewer"], "availableAudience":["reviewer","RENÉE"]
	})
}
fn plan(submission: Value) -> Value {
	serde_json::to_value(prepare(&serde_json::from_value(submission).unwrap())).unwrap()
}

#[test]
fn a_line_to_an_agent_goes_as_written_and_leaves_room_commands_to_the_conversation() {
	for place in ["room", "direct"] {
		let mut line = form("/review the retry loop");
		line["place"] = json!(place);
		line["toAgent"] = json!(true);
		assert_eq!(
			plan(line.clone()),
			json!({"kind":"send","text":"/review the retry loop"})
		);
		line["text"] = json!("/topic hijack");
		assert_eq!(
			plan(line.clone())["kind"],
			"send",
			"a room command is the agent's text here"
		);
		line["text"] = json!("/review");
		line["files"] = json!([{"name":"report.txt","mime":"text/plain","size":12}]);
		assert_eq!(plan(line.clone())["kind"], "refused", "a command carries no files");
		line["text"] = json!("see /review");
		assert_eq!(
			plan(line)["kind"],
			"send",
			"a line that only names a command carries them"
		);
	}
	let mut room = form("/topic hijack");
	room["audience"] = json!([]);
	assert_eq!(
		plan(room)["kind"],
		"command",
		"the conversation's own field still runs room commands"
	);
}

#[test]
fn saved_room_audience_uses_the_mentions_read_by_every_member() {
	let line = plan(form("Read the `@literal` example."));
	let text = line["text"].as_str().unwrap();
	assert_eq!(text, "@Renée @Reviewer\n\nRead the `@literal` example.");
	for target in ["renée", "Reviewer"] {
		assert!(Mentions::of_line("Author", text, Some(target)).member);
	}
	assert!(!Mentions::of_line("Author", text, Some("literal")).member);
	for explicit in ["**@Other** replies", "@everyone replies"] {
		let mut turn = form(explicit);
		turn["availableAudience"] = json!([]);
		assert_eq!(plan(turn)["text"], explicit);
	}
	let mut files = form("");
	files["files"] = json!([{"name":"report.txt","mime":"text/plain","size":12}]);
	assert_eq!(plan(files.clone())["text"], "@Renée @Reviewer");
	files["text"] = json!("attached");
	assert_eq!(plan(files)["text"], "@Renée @Reviewer\n\nattached");
}

#[test]
fn audience_respects_scope_grammar_and_the_final_line_limit() {
	for (field, value) in [
		("place", json!("direct")),
		("editing", json!(true)),
		("keeping", json!(true)),
	] {
		let mut turn = form("Original");
		turn[field] = value;
		assert_eq!(plan(turn)["text"], "Original");
	}
	assert_eq!(plan(form("/me waves"))["text"], "/me waves");
	assert_eq!(plan(form("/help"))["kind"], "command");
	let mut missing = form("Continue");
	missing["availableAudience"] = json!(["Reviewer"]);
	assert!(plan(missing)["why"].as_str().unwrap().contains("Renée is offline"));
	let mut limited = form("ok");
	limited["lineLimit"] = json!("@Renée @Reviewer\n\nok".len() - 1);
	assert_eq!(plan(limited.clone())["kind"], "refused");
	limited["lineLimit"] = json!("@Renée @Reviewer\n\nok".len());
	assert_eq!(plan(limited)["kind"], "send");
	for names in [
		vec!["room"],
		vec!["a.b"],
		vec!["trailing-"],
		vec!["a b"],
		vec!["a", "A"],
	] {
		assert!(Audience::from_names(&names).is_none());
		assert!(serde_json::from_value::<Audience>(json!(names)).is_err());
	}
	let mut turn = form("Team report.");
	let names: Vec<_> = (0..32).map(|index| format!("member-{index}")).collect();
	turn["audience"] = json!(names);
	turn["availableAudience"] = json!(names);
	let line = plan(turn);
	let text = line["text"].as_str().unwrap();
	assert!(
		names
			.iter()
			.all(|name| Mentions::of_line("Author", text, Some(name)).member)
	);
	let too_many: Vec<_> = (0..33).map(|index| format!("member-{index}")).collect();
	assert!(serde_json::from_value::<Audience>(json!(too_many)).is_err());
}

#[test]
fn a_prepared_line_written_again_sends_unchanged() {
	for audience in [json!(["Renée", "Reviewer"]), json!([])] {
		let addressed = |line: &str| {
			if audience == json!([]) {
				line.to_string()
			} else {
				format!("@Renée @Reviewer\n\n{line}")
			}
		};
		let turn = |text: &str, written: bool| {
			let mut turn = form(text);
			turn["audience"] = audience.clone();
			turn["written"] = json!(written);
			plan(turn)
		};
		for (typed, sent) in [
			("Late", addressed("Late")),
			("/shrug", addressed("¯\\_(ツ)_/¯")),
			("/shrug Late", addressed("Late ¯\\_(ツ)_/¯")),
			("/shrug /join x", "/join x ¯\\_(ツ)_/¯".to_string()),
			("//later", addressed("//later")),
			("/etc/hosts", addressed("/etc/hosts")),
		] {
			assert_eq!(turn(typed, false)["text"], sent, "{typed}");
			assert_eq!(
				turn(&sent, true),
				json!({"kind":"send","text":sent}),
				"{typed} written again"
			);
		}
		for command in ["/join x", "/me waves", "/nosuch x"] {
			assert_eq!(turn(command, true)["kind"], "send", "{command} written again is words");
		}
	}
}
