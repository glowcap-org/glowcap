//! How a form is asked one question at a time under one held request, and
//! the one answer the adapter reads once its last question is answered.
use super::*;

/// The request `claude-agent-acp` 0.117.1 made for one question, recorded
/// through the bot's relay.
const RECORDED: &str =
	include_str!("../../../../../../../tests/bot_harness/acp/claude-agent-acp-0.117.1.ask-question.jsonl");

/// The request `codex-acp` 2.15.0 made for one question with two options,
/// recorded through the bot's relay.
const CODEX_RECORDED: &str =
	include_str!("../../../../../../../tests/bot_harness/acp/codex-acp-2.15.0.ask-question.jsonl");

/// The recorded Codex request's params, as the Codex plug shapes them.
fn codex_recorded() -> Value {
	let mut params = serde_json::from_str::<Value>(CODEX_RECORDED).unwrap()["params"].take();
	crate::bot::adapter::codex::questions(&mut params);
	params
}

/// The recorded request's params.
fn recorded() -> Value {
	serde_json::from_str::<Value>(RECORDED).unwrap()["params"].take()
}

/// `params` with each `question_<n>` naming `question_<n>_custom` for its
/// written answer, as the Claude plug names them.
fn paired(mut params: Value, questions: usize) -> Value {
	for n in 0..questions {
		let property = &mut params["requestedSchema"]["properties"][format!("question_{n}")];
		form::name_written_answer(property, &format!("question_{n}_custom"));
	}
	params
}

/// A form as the adapter builds it for two questions: the message is
/// generic, and each field's description is its question.
fn two_questions() -> Value {
	let custom = json!({"type": "string", "title": "Other",
		"description": "Type your own answer, or add a note to the option you chose above (optional)."});
	json!({"mode": "form", "sessionId": "s", "message": "Please answer the following questions.",
	"requestedSchema": {"type": "object", "properties": {
		"question_0": {"type": "string", "title": "Color", "description": "Which color?",
			"oneOf": [{"const": "Red", "title": "Red"}, {"const": "Blue", "title": "Blue"}]},
		"question_0_custom": custom,
		"question_1": {"type": "string", "title": "Size", "description": "Which size?",
			"oneOf": [{"const": "Small", "title": "Small"}, {"const": "Large", "title": "Large"}]},
		"question_1_custom": custom,
	}}})
}

fn written(text: &str) -> Answer {
	Answer {
		choice: None,
		text: text.into(),
	}
}

fn result(id: i64, result: Value) -> Value {
	json!({"jsonrpc": "2.0", "id": id, "result": result})
}

fn accepted(id: i64, content: Value) -> Value {
	result(id, json!({"action": "accept", "content": content}))
}

fn question(prompt: &str, choices: &[&str], free_text: bool) -> Ask {
	Ask {
		asking: Asking::Question,
		prompt: prompt.into(),
		choices: choices.iter().map(|&choice| choice.to_owned()).collect(),
		free_text,
	}
}

fn ask(key: &str, ask: Ask) -> Act {
	Act::Ask { key: key.into(), ask }
}

fn settled(key: &str, answer: Option<Answer>) -> Act {
	Act::Settled {
		key: key.into(),
		answer,
	}
}

/// Claude Code's question shows its choices, their descriptions, and a
/// written answer, and a pick, a written answer, or both answer it.
#[test]
fn a_recorded_question_takes_a_pick_a_written_answer_or_both() {
	let shown = || {
		question(
			"Do you prefer red or blue?\n\nColor\n\n- Red: You prefer red.\n- Blue: You prefer blue.",
			&["Red", "Blue"],
			true,
		)
	};
	let both = Answer {
		choice: Some(0),
		text: "a darker one".into(),
	};
	let answers = [
		(Some(pick(0)), accepted(0, json!({"question_0": "Red"}))),
		(
			Some(written("Green")),
			accepted(0, json!({"question_0_custom": "Green"})),
		),
		(
			Some(both),
			accepted(0, json!({"question_0": "Red", "question_0_custom": "a darker one"})),
		),
		(None, result(0, json!({"action": "decline"}))),
	];
	for (answer, answered) in answers {
		let mut asked = asked(Permission::Full);
		let out = request(&mut asked, 0, "elicitation/create", paired(recorded(), 1));
		assert!(out.lines.is_empty());
		assert_eq!(acts(out), [ask("0", shown())]);
		let out = asked.answer("0", answer.clone());
		assert_eq!(parsed(&out), [answered]);
		assert_eq!(acts(out), [settled("0", answer)]);
	}
}

/// Each answer but the last settles its question and asks the next under a
/// new key with nothing written, and the last answers the adapter once with
/// every value gathered.
#[test]
fn a_form_of_two_questions_asks_them_in_turn_and_answers_once() {
	let mut asked = asked(Permission::Full);
	let out = request(&mut asked, 7, "elicitation/create", paired(two_questions(), 2));
	let first = question(
		"Please answer the following questions.\n\nWhich color?",
		&["Red", "Blue"],
		true,
	);
	assert_eq!(acts(out), [ask("0", first)]);
	let out = asked.answer("0", Some(pick(1)));
	assert!(out.lines.is_empty(), "{:?}", out.lines);
	assert_eq!(
		acts(out),
		[
			settled("0", Some(pick(1))),
			ask("1", question("Which size?", &["Small", "Large"], true))
		]
	);
	assert_eq!(
		asked.answer("0", Some(pick(0))),
		Exchanged::default(),
		"the first key settled"
	);
	let out = asked.answer("1", Some(written("Medium")));
	assert_eq!(
		parsed(&out),
		[accepted(
			7,
			json!({"question_0": "Blue", "question_1_custom": "Medium"})
		)]
	);
	assert_eq!(acts(out), [settled("1", Some(written("Medium")))]);
	assert!(asked.held.is_empty());
}

/// A question that takes several of its choices answers with the one pick
/// in an array, and with its written-only value in an array when the answer
/// is only written. A yes-or-no field answers `true` or `false`.
#[test]
fn a_multi_select_answers_an_array_and_a_yes_or_no_a_boolean() {
	let mut asked = asked(Permission::Full);
	let several = json!({"message": "Which toppings?", "requestedSchema": {"type": "object", "properties": {
		"question_0": {"type": "array", "title": "Toppings",
			"items": {"anyOf": [{"const": "Cheese", "title": "Cheese"}, {"const": "Basil", "title": "Basil"}]}},
	}}});
	let out = request(&mut asked, 1, "elicitation/create", several.clone());
	let shown = question("Which toppings?\n\nToppings", &["Cheese", "Basil"], false);
	assert_eq!(acts(out), [ask("0", shown)]);
	assert_eq!(
		parsed(&asked.answer("0", Some(pick(1)))),
		[accepted(1, json!({"question_0": ["Basil"]}))]
	);

	let mut other = several;
	let properties = &mut other["requestedSchema"]["properties"];
	properties["question_0_custom"] = json!({"type": "string", "title": "Other"});
	properties["question_0"]["_meta"] = json!({});
	assert!(form::name_written_answer(
		&mut properties["question_0"],
		"question_0_custom"
	));
	assert!(form::name_written_only_choice(
		&mut properties["question_0"],
		"Something else"
	));
	request(&mut asked, 4, "elicitation/create", other);
	assert_eq!(
		parsed(&asked.answer("1", Some(written("Olives")))),
		[accepted(
			4,
			json!({"question_0": ["Something else"], "question_0_custom": "Olives"})
		)]
	);

	let yes_or_no = json!({"message": "Proceed?", "requestedSchema": {"type": "object", "properties": {
		"go": {"type": "boolean"},
	}}});
	let out = request(&mut asked, 2, "elicitation/create", yes_or_no.clone());
	assert_eq!(acts(out), [ask("2", question("Proceed?", &["Yes", "No"], false))]);
	assert_eq!(
		parsed(&asked.answer("2", Some(pick(0)))),
		[accepted(2, json!({"go": true}))]
	);
	request(&mut asked, 3, "elicitation/create", yes_or_no);
	assert_eq!(
		parsed(&asked.answer("3", Some(pick(1)))),
		[accepted(3, json!({"go": false}))]
	);
}

/// A field of a type the bot cannot ask, a written-answer field that is
/// missing or is not a plain written field, a written-only value with no
/// written answer beside it, a mode other than a form, or questions that
/// together keep more than one entry's bytes decline the whole form at
/// once.
#[test]
fn a_form_with_a_field_the_bot_cannot_ask_is_declined() {
	let mut asked = asked(Permission::Full);
	let mut number = two_questions();
	number["requestedSchema"]["properties"]["question_2"] = json!({"type": "number"});
	let mut missing = two_questions();
	form::name_written_answer(
		&mut missing["requestedSchema"]["properties"]["question_0"],
		"question_9_custom",
	);
	let mut choice = two_questions();
	form::name_written_answer(&mut choice["requestedSchema"]["properties"]["question_0"], "question_1");
	let mut alone = two_questions();
	form::name_written_only_choice(&mut alone["requestedSchema"]["properties"]["question_0"], "Other");
	let mut mode = two_questions();
	mode["mode"] = json!(7);
	let many: serde_json::Map<String, Value> = (0..2000)
		.map(|n| (format!("f{n:04}"), json!({"type": "boolean"})))
		.collect();
	let many = json!({"message": "m".repeat(100), "requestedSchema": {"type": "object", "properties": many}});
	let blank = json!({"message": "", "requestedSchema": {"type": "object", "properties": {"a": {"type": "string"}}}});
	for params in [number, missing, choice, alone, mode, many, blank] {
		let out = request(&mut asked, 4, "elicitation/create", params.clone());
		assert_eq!(parsed(&out), [result(4, json!({"action": "decline"}))]);
		assert!(out.signals.is_empty());
	}
	assert!(asked.held.is_empty());
}

/// An answer that would leave a form holding more than one entry's bytes
/// declines the form instead of asking its next question.
#[test]
fn an_answer_that_overfills_its_form_declines_it() {
	let mut asked = asked(Permission::Full);
	request(&mut asked, 8, "elicitation/create", paired(two_questions(), 2));
	let long = Answer {
		choice: Some(0),
		text: "x".repeat(MAX_BODY_BYTES),
	};
	let out = asked.answer("0", Some(long));
	assert_eq!(parsed(&out), [result(8, json!({"action": "decline"}))]);
	assert_eq!(acts(out), [settled("0", None)]);
	assert!(asked.held.is_empty());
}

/// A cancel or a withdrawal while a form's second question waits answers
/// the form's request once and settles the key that waits.
#[test]
fn a_cancel_or_a_withdrawal_mid_form_settles_the_waiting_question() {
	let mut asked = asked(Permission::Full);
	request(&mut asked, 5, "elicitation/create", paired(two_questions(), 2));
	asked.answer("0", Some(pick(0)));
	let out = asked.cancel();
	assert_eq!(parsed(&out), [result(5, json!({"action": "cancel"}))]);
	assert_eq!(acts(out), [settled("1", None)]);

	request(&mut asked, 6, "elicitation/create", paired(two_questions(), 2));
	asked.answer("2", Some(pick(0)));
	let mut out = Exchanged::default();
	asked.withdrawn(&json!({"requestId": 6}), &mut out);
	assert_eq!(parsed(&out), [result(6, json!({"action": "cancel"}))]);
	assert_eq!(acts(out), [settled("3", None)]);
}

/// A form with no message asks each question by its own field's label, the
/// first as the rest.
#[test]
fn a_form_with_no_message_asks_each_field_by_its_label() {
	let mut asked = asked(Permission::Full);
	let mut form = two_questions();
	form["message"] = json!("");
	let out = request(&mut asked, 7, "elicitation/create", paired(form, 2));
	assert_eq!(acts(out), [ask("0", question("Which color?", &["Red", "Blue"], true))]);
	let out = asked.answer("0", Some(pick(0)));
	let second = question("Which size?", &["Small", "Large"], true);
	assert_eq!(acts(out), [settled("0", Some(pick(0))), ask("1", second)]);
}

/// The recorded request with no field named for a written answer, as Codex
/// or an MCP server's form arrives, is asked field by field in name order:
/// the choices alone, then the written field.
#[test]
fn a_form_without_a_named_written_answer_is_asked_field_by_field() {
	let mut asked = asked(Permission::Full);
	let out = request(&mut asked, 0, "elicitation/create", recorded());
	let first = question(
		"Do you prefer red or blue?\n\nColor\n\n- Red: You prefer red.\n- Blue: You prefer blue.",
		&["Red", "Blue"],
		false,
	);
	assert_eq!(acts(out), [ask("0", first)]);
	let out = asked.answer("0", Some(pick(1)));
	let second = question(
		"Type your own answer, or add a note to the option you chose above (optional).",
		&[],
		true,
	);
	assert_eq!(acts(out), [settled("0", Some(pick(1))), ask("1", second)]);
	assert_eq!(
		parsed(&asked.answer("1", Some(written("navy")))),
		[accepted(0, json!({"question_0": "Blue", "question_0_custom": "navy"}))]
	);
}

/// Codex's question asks its own words with its described options and a
/// written answer. A pick answers the choice, a written answer goes in the
/// note, and a written answer alone gives the choice the option the adapter
/// offers for the note. An answer with neither declines the form, so the
/// choice never takes that option by itself.
#[test]
fn a_recorded_codex_question_asks_once_and_takes_a_pick_or_a_written_answer() {
	let shown = || {
		question(
			"Do you prefer red or blue?\n\n- red: The warm one.\n- blue: The cool one.",
			&["red", "blue"],
			true,
		)
	};
	let answers = [
		(pick(0), json!({"color": "red"})),
		(
			written("green"),
			json!({"color": "None of the above", "color_note": "green"}),
		),
		(
			Answer {
				choice: Some(0),
				text: "a darker one".into(),
			},
			json!({"color": "red", "color_note": "a darker one"}),
		),
	];
	for (answer, content) in answers {
		let mut asked = asked(Permission::Full);
		let out = request(&mut asked, 0, "elicitation/create", codex_recorded());
		assert_eq!(acts(out), [ask("0", shown())]);
		let out = asked.answer("0", Some(answer.clone()));
		assert_eq!(parsed(&out), [accepted(0, content)]);
		assert_eq!(acts(out), [settled("0", Some(answer))]);
	}
	let mut asked = asked(Permission::Full);
	request(&mut asked, 0, "elicitation/create", codex_recorded());
	let out = asked.answer("0", Some(written("")));
	assert_eq!(parsed(&out), [result(0, json!({"action": "decline"}))]);
}

/// A Codex form of two questions asks each in its own words, one after the
/// other, and answers once.
#[test]
fn a_codex_form_of_two_questions_asks_both() {
	let mut params = serde_json::from_str::<Value>(CODEX_RECORDED).unwrap()["params"].take();
	let properties = &mut params["requestedSchema"]["properties"];
	let mut size = properties["color"].clone();
	size["title"] = json!("Small or large?");
	size["oneOf"][0] = json!({"const": "small", "title": "small"});
	size["oneOf"][1] = json!({"const": "large", "title": "large"});
	let mut note = properties["color_note"].clone();
	note["_meta"]["codex"]["questionId"] = json!("size");
	properties["size"] = size;
	properties["size_note"] = note;
	crate::bot::adapter::codex::questions(&mut params);
	let mut asked = asked(Permission::Full);
	let out = request(&mut asked, 3, "elicitation/create", params);
	let first = question(
		"Do you prefer red or blue?\n\n- red: The warm one.\n- blue: The cool one.",
		&["red", "blue"],
		true,
	);
	assert_eq!(acts(out), [ask("0", first)]);
	let out = asked.answer("0", Some(pick(1)));
	let second = question("Small or large?", &["small", "large"], true);
	assert_eq!(acts(out), [settled("0", Some(pick(1))), ask("1", second)]);
	assert_eq!(
		parsed(&asked.answer("1", Some(pick(0)))),
		[accepted(3, json!({"color": "blue", "size": "small"}))]
	);
}
