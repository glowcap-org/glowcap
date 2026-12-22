use super::*;

#[test]
fn a_partial_or_oversized_frame_is_never_a_command() {
	let command = b"{}\n";
	assert!(frame(&mut &command[..2], 3).is_err());
	assert!(frame(&mut &command[..], 2).is_err());
	assert_eq!(frame(&mut &command[..], 3).unwrap(), Some(json!({})));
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
		let numbered = serde_json::to_value(read.numbered(7)).unwrap();
		assert_eq!(numbered["request"], 7);
		assert_eq!(
			serde_json::to_value(Command::deserialize(&numbered).unwrap()).unwrap(),
			line
		);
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
}

#[test]
fn an_outcome_and_a_reply_read_back_as_they_were_written() {
	for outcome in [
		Outcome::Over,
		Outcome::Taken,
		Outcome::Invalid("why".into()),
		Outcome::Busy,
	] {
		assert_eq!(Outcome::of(&outcome.json()), Some(outcome.clone()));
		let reply = Reply::of(&Reply::to(&json!({"request": 3}), &outcome, true)).unwrap();
		assert!(reply.request == 3 && reply.outcome == outcome && reply.ended);
	}
	assert_eq!(Outcome::of(&json!({})), None);
	assert!(Reply::of(&json!({"result": {"request": 3}})).is_none());
}
