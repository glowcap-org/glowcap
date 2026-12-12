//! What the bot answers each request an adapter makes, and how a held
//! request settles: answered, cancelled with the turn, or withdrawn.
use super::*;
use crate::bot::harness::Permission;

fn asked(permission: Permission) -> Asked {
	Asked::new(Ceiling::new(permission, "/nowhere"))
}

fn request(asked: &mut Asked, id: i64, method: &str, params: Value) -> Exchanged {
	let mut out = Exchanged::default();
	asked.request(&json!(id), method, &params, &mut out);
	out
}

fn parsed(out: &Exchanged) -> Vec<Value> {
	out.lines
		.iter()
		.map(|line| serde_json::from_str(line).unwrap())
		.collect()
}

fn acts(out: Exchanged) -> Vec<Act> {
	out.signals
		.into_iter()
		.map(|signal| match signal {
			Signal::Step(step) => step.act,
			other => panic!("not a step: {other:?}"),
		})
		.collect()
}

fn choosing() -> Value {
	json!({
		"mode": "form",
		"message": "Which branch?",
		"requestedSchema": {"type": "object", "properties": {
			"branch": {"type": "string", "title": "Branch", "oneOf": [
				{"const": "main", "title": "Main"},
				{"const": "dev", "title": "Development"},
			]},
		}},
	})
}

fn pick(choice: u8) -> Answer {
	Answer {
		choice: Some(choice),
		text: String::new(),
	}
}

#[test]
fn a_question_with_choices_is_held_and_answered_with_the_chosen_value() {
	let mut asked = asked(Permission::Full);
	let out = request(&mut asked, 5, "elicitation/create", choosing());
	assert!(out.lines.is_empty());
	let [Act::Ask { key, ask }] = &acts(out)[..] else {
		panic!("not one ask");
	};
	assert_eq!(key, "0", "the first request held takes the first key");
	assert_eq!(
		(ask.asking, ask.prompt.as_str(), &ask.choices[..], ask.free_text),
		(
			Asking::Question,
			"Which branch?\n\nBranch",
			&["Main".to_owned(), "Development".to_owned()][..],
			false
		)
	);
	let out = asked.answer("0", Some(pick(1)));
	assert_eq!(
		parsed(&out),
		[json!({"jsonrpc": "2.0", "id": 5, "result": {"action": "accept", "content": {"branch": "dev"}}})]
	);
	assert_eq!(
		acts(out),
		[Act::Settled {
			key: "0".into(),
			answer: Some(pick(1))
		}]
	);
	assert_eq!(
		asked.answer("0", Some(pick(0))),
		Exchanged::default(),
		"it settles once"
	);
}

#[test]
fn a_free_text_question_takes_what_was_written_and_an_empty_answer_declines() {
	let mut asked = asked(Permission::Full);
	let params = json!({
		"message": "Name the release",
		"requestedSchema": {"type": "object", "properties": {"name": {"type": "string"}}},
	});
	let [Act::Ask { ask, .. }] = &acts(request(&mut asked, 1, "elicitation/create", params.clone()))[..] else {
		panic!("not one ask");
	};
	assert!(ask.free_text && ask.choices.is_empty());
	let written = Answer {
		choice: None,
		text: "Spring".into(),
	};
	let out = asked.answer("0", Some(written.clone()));
	assert_eq!(
		parsed(&out)[0]["result"],
		json!({"action": "accept", "content": {"name": "Spring"}})
	);
	request(&mut asked, 2, "elicitation/create", params);
	let out = asked.answer("1", Some(Answer::default()));
	assert_eq!(parsed(&out)[0]["result"], json!({"action": "decline"}));
	assert_eq!(
		acts(out),
		[Act::Settled {
			key: "1".into(),
			answer: None
		}]
	);
}

#[test]
fn a_question_the_bot_cannot_show_is_declined_at_once() {
	let mut asked = asked(Permission::Full);
	let string = json!({"type": "string"});
	for params in [
		json!({"mode": "url", "message": "Sign in", "url": "https://example.com", "elicitationId": "e"}),
		json!({"message": "Two", "requestedSchema": {"type": "object", "properties": {"a": string, "b": string}}}),
		json!({"message": "Count", "requestedSchema": {"type": "object", "properties": {"n": {"type": "number"}}}}),
		json!({"message": "None", "requestedSchema": {"type": "object", "properties": {}}}),
	] {
		let out = request(&mut asked, 3, "elicitation/create", params.clone());
		assert_eq!(parsed(&out)[0]["result"], json!({"action": "decline"}), "{params}");
		assert!(out.signals.is_empty());
	}
}

#[test]
fn an_open_approval_answers_with_the_chosen_option_and_a_refused_one_is_never_asked() {
	let mut asked = asked(Permission::Safe);
	let params = json!({
		"sessionId": "s",
		"title": "Run the tests",
		"subject": {"type": "command", "command": "cargo test", "cwd": "/work"},
		"options": [
			{"optionId": "yes", "name": "Allow", "kind": "allow_once"},
			{"optionId": "no", "name": "Reject", "kind": "reject_once"},
		],
	});
	let [Act::Ask { ask, .. }] = &acts(request(&mut asked, 9, "session/request_permission", params.clone()))[..] else {
		panic!("not one ask");
	};
	assert_eq!(
		(ask.asking, &ask.choices[..]),
		(Asking::Approval, &["Allow".to_owned(), "Reject".to_owned()][..])
	);
	let out = asked.answer("0", Some(pick(0)));
	assert_eq!(
		parsed(&out)[0]["result"],
		json!({"outcome": {"outcome": "selected", "optionId": "yes"}})
	);
	request(&mut asked, 10, "session/request_permission", params);
	let out = asked.answer("1", Some(pick(7)));
	assert_eq!(
		parsed(&out)[0]["result"],
		json!({"outcome": {"outcome": "selected", "optionId": "no"}})
	);
	assert_eq!(
		acts(out),
		[Act::Settled {
			key: "1".into(),
			answer: None
		}]
	);

	let mut asked = self::asked(Permission::Full);
	let full = request(
		&mut asked,
		1,
		"session/request_permission",
		json!({"title": "Run the tests", "options": []}),
	);
	assert_eq!(parsed(&full)[0]["result"], json!({"outcome": {"outcome": "cancelled"}}));
	assert!(full.signals.is_empty());
}

#[test]
fn a_cancelled_turn_settles_every_held_request_and_a_withdrawn_one_is_refused() {
	let mut asked = asked(Permission::Safe);
	request(&mut asked, 1, "elicitation/create", choosing());
	let permission = json!({
		"title": "Edit",
		"options": [{"optionId": "yes", "name": "Allow", "kind": "allow_once"}],
	});
	request(&mut asked, 2, "session/request_permission", permission);
	let out = asked.cancel();
	assert_eq!(
		parsed(&out)
			.iter()
			.map(|line| line["result"].clone())
			.collect::<Vec<_>>(),
		[
			json!({"action": "cancel"}),
			json!({"outcome": {"outcome": "cancelled"}})
		]
	);
	assert_eq!(acts(out).len(), 2);
	assert_eq!(asked.cancel(), Exchanged::default());

	request(&mut asked, 3, "elicitation/create", choosing());
	let mut out = Exchanged::default();
	asked.withdrawn(&json!({"requestId": 3}), &mut out);
	assert_eq!(parsed(&out)[0]["error"]["code"], json!(rpc::REQUEST_CANCELLED));
	assert_eq!(
		acts(out),
		[Act::Settled {
			key: "2".into(),
			answer: None
		}]
	);
	let mut out = Exchanged::default();
	asked.withdrawn(&json!({"requestId": 3}), &mut out);
	assert_eq!(out, Exchanged::default(), "a settled request is withdrawn once");
}

#[test]
fn a_repeated_id_and_an_unknown_method_are_refused() {
	let mut asked = asked(Permission::Full);
	request(&mut asked, 1, "elicitation/create", choosing());
	let again = request(&mut asked, 1, "elicitation/create", choosing());
	assert_eq!(parsed(&again)[0]["error"]["code"], json!(rpc::INVALID_REQUEST));
	let unknown = request(&mut asked, 2, "fs/read_text_file", json!({}));
	assert_eq!(parsed(&unknown)[0]["error"]["code"], json!(rpc::METHOD_NOT_FOUND));
}

#[test]
fn a_full_request_table_declines_only_the_new_question_and_accepts_another_after_an_answer() {
	let mut asked = asked(Permission::Safe);
	for id in 0..MAX_ENTRIES {
		let out = request(&mut asked, id as i64, "elicitation/create", choosing());
		assert_eq!(out.signals.len(), 1);
	}
	let out = request(&mut asked, MAX_ENTRIES as i64, "elicitation/create", choosing());
	assert_eq!(parsed(&out)[0]["result"], json!({"action": "decline"}));
	assert!(out.signals.is_empty());
	assert_eq!(asked.held.len(), MAX_ENTRIES);
	assert_eq!(
		parsed(&asked.answer("0", Some(pick(0))))[0]["result"]["action"],
		"accept"
	);
	let out = request(&mut asked, MAX_ENTRIES as i64, "elicitation/create", choosing());
	assert_eq!(out.signals.len(), 1);
}

#[test]
fn the_key_and_identifiers_retained_for_an_answer_fit_one_body_at_the_boundary() {
	let mut asked = asked(Permission::Safe);
	let id = json!("question");
	let mut params = choosing();
	let field = "branch";
	// The two choices below carry one nonempty value in total.
	let id_bytes = r#""question""#.len() + "question".len();
	let fits = MAX_BODY_BYTES - id_bytes - "0".len() - field.len();
	for size in [fits, fits + 1] {
		params["requestedSchema"]["properties"][field]["oneOf"] =
			json!([{"title": "A", "const": "a".repeat(size)}, {"title": "B", "const": ""}]);
		let mut out = Exchanged::default();
		asked.request(&id, "elicitation/create", &params, &mut out);
		if size == fits {
			assert_eq!(out.signals.len(), 1);
			let result = parsed(&asked.answer("0", Some(pick(1))));
			assert_eq!(result[0]["id"], id);
			assert_eq!(result[0]["result"]["action"], "accept");
		} else {
			let result = parsed(&out);
			assert_eq!(result[0]["id"], id);
			assert_eq!(result[0]["result"]["action"], "decline");
		}
	}
	let mut out = Exchanged::default();
	asked.request(&json!({"not": "an id"}), "elicitation/create", &choosing(), &mut out);
	assert_eq!(parsed(&out)[0]["id"], Value::Null);
	assert_eq!(parsed(&out)[0]["error"]["code"], rpc::INVALID_REQUEST);
	assert!(asked.held.is_empty());
}

#[test]
fn an_oversized_request_id_is_declined_without_taking_a_control() {
	let mut asked = asked(Permission::Full);
	let id = json!("x".repeat(MAX_BODY_BYTES / 2));
	let mut out = Exchanged::default();
	asked.request(&id, "elicitation/create", &choosing(), &mut out);
	assert_eq!(
		parsed(&out),
		[json!({"jsonrpc": "2.0", "id": id, "result": {"action": "decline"}})]
	);
	assert!(out.signals.is_empty());
	assert!(asked.held.is_empty());

	let out = request(&mut asked, 5, "elicitation/create", choosing());
	assert!(matches!(&acts(out)[..], [Act::Ask { key, .. }] if key == "0"));
}

#[test]
fn a_reused_id_gets_a_new_key_and_the_old_key_answers_nothing() {
	let mut asked = asked(Permission::Full);
	let [Act::Ask { key: first, .. }] = &acts(request(&mut asked, 5, "elicitation/create", choosing()))[..] else {
		panic!("not one ask");
	};
	let first = first.clone();
	let mut out = Exchanged::default();
	asked.withdrawn(&json!({"requestId": 5}), &mut out);
	assert_eq!(parsed(&out)[0]["error"]["code"], json!(rpc::REQUEST_CANCELLED));

	let [Act::Ask { key: second, .. }] = &acts(request(&mut asked, 5, "elicitation/create", choosing()))[..] else {
		panic!("not one ask");
	};
	let second = second.clone();
	assert_ne!(
		first, second,
		"the adapter reused the id, and the bot did not reuse the key"
	);
	assert_eq!(
		asked.answer(&first, Some(pick(0))),
		Exchanged::default(),
		"a late answer to the withdrawn request settles nothing"
	);
	let out = asked.answer(&second, Some(pick(0)));
	assert_eq!(parsed(&out)[0]["id"], json!(5));
	assert_eq!(parsed(&out)[0]["result"]["action"], "accept");
}
