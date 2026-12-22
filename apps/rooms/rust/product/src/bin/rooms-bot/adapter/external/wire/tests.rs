use super::*;
use serde_json::{Value, json};

#[test]
fn a_partial_or_oversized_frame_is_never_a_command() {
	let command = b"{}\n";
	assert!(frame::<Value>(&mut &command[..2], 3).is_err());
	assert!(frame::<Value>(&mut &command[..], 2).is_err());
	assert_eq!(frame(&mut &command[..], 3).unwrap(), Some(json!({})));
	let other = frame::<Line>(&mut &b"{\"verb\":\n"[..], 64).unwrap_err();
	assert_eq!(other.kind(), std::io::ErrorKind::InvalidData);
}

#[test]
fn the_refusal_of_long_text_names_the_limit_it_holds() {
	assert!(
		TOO_LONG.contains(&format!("{} KiB", MAX_TEXT_BYTES / 1024)),
		"{TOO_LONG}"
	);
}

#[test]
fn each_command_reads_back_under_its_verbs_name() {
	let (id, text) = (|| "k.1".to_owned(), || "words".to_owned());
	let commands = [
		(
			Verb::Step,
			Command::Step {
				id: id(),
				title: "t".into(),
				text: text(),
				failed: true,
			},
		),
		(Verb::Thought, Command::Thought { id: id(), text: text() }),
		(Verb::Answer, Command::Answer { id: id(), text: text() }),
		(
			Verb::Fail,
			Command::Fail {
				text: text(),
				unbegun: true,
				kind: Some(crate::bot::harness::FailureKind::UsageLimit),
			},
		),
	];
	for (verb, command) in commands {
		let line = serde_json::to_value(&command).unwrap();
		assert_eq!(line["verb"], verb.name());
		let read = Command::deserialize(&line).unwrap();
		let numbered = json!(Numbered {
			request: 7,
			command: &read
		});
		let Numbered { request, command } = Numbered::<Command>::deserialize(&numbered).unwrap();
		assert_eq!((request, json!(command)), (7, line));
	}
	assert_eq!(
		serde_json::to_value(Command::Fail {
			text: String::new(),
			unbegun: false,
			kind: None,
		})
		.unwrap(),
		json!({"verb": "fail", "text": ""})
	);
	assert!(Command::deserialize(&json!({"verb": "attend"})).is_err());
	assert!(Command::deserialize(&json!({"verb": "answer", "text": "no turn"})).is_err());
	assert_eq!(Verb::named("fail"), Some(Verb::Fail));
	assert_eq!(Verb::named("attend"), None);
}

#[test]
fn a_reply_reads_back_as_it_was_written_and_a_command_answer_may_name_no_outcome() {
	for outcome in [
		Outcome::Over,
		Outcome::Taken,
		Outcome::Invalid("why".into()),
		Outcome::Busy,
	] {
		let written = json!(Line::Reply(Reply {
			request: 3,
			outcome: outcome.clone(),
			ended: true,
		}));
		let Line::Reply(reply) = Line::deserialize(&written).unwrap() else {
			panic!("expected a reply, got {written}")
		};
		assert!(reply.request == 3 && reply.outcome == outcome && reply.ended);
		assert_eq!(
			Option::<Outcome>::deserialize(&json!(Some(&outcome))).unwrap(),
			Some(outcome)
		);
	}
	assert_eq!(Option::<Outcome>::deserialize(&json!(None::<Outcome>)).unwrap(), None);
	assert!(Line::deserialize(&json!({"reply": {"request": 3}})).is_err());
}

#[test]
fn the_agent_reads_a_prompt_and_a_stop_by_their_kind() {
	let prompt = Shown::Prompt {
		id: "k.1".into(),
		text: "go".into(),
		joins: false,
		instructions: None,
		env: Environment::from([("NAME".into(), "value".into())]),
	};
	assert_eq!(
		json!(prompt),
		json!({"kind": "prompt", "id": "k.1", "text": "go", "joins": false, "env": {"NAME": "value"}})
	);
	assert_eq!(
		json!(Shown::Stop { id: "k.1".into() }),
		json!({"kind": "stop", "id": "k.1"})
	);
}
