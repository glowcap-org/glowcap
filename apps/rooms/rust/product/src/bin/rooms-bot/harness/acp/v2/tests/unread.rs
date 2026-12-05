//! Lines the client cannot read: one too long to read whole, which the
//! scanner skipped, and one that is no JSON-RPC message.
use super::*;
use crate::bot::harness::{Exchanged, Scanner, Skipped};

fn scanned(line: &[u8]) -> Skipped {
	let mut scanner = Scanner::default();
	scanner.feed(line);
	scanner.finish()
}

#[test]
fn a_skipped_request_is_refused_by_its_id_and_a_skipped_notification_answers_nothing() {
	let mut run = working(false);
	let request = br#"{"jsonrpc":"2.0","id":9,"method":"session/request_permission","params":{"x":"y"}}"#;
	let out = run::skipped(&mut run.client, &scanned(request));
	assert_eq!(
		out.lines,
		[rpc::error(&json!(9), rpc::INVALID_REQUEST, run::TOO_LONG_REQUEST)]
	);
	let notification = br#"{"jsonrpc":"2.0","method":"session/update","params":{"x":"y"}}"#;
	assert_eq!(
		run::skipped(&mut run.client, &scanned(notification)),
		Exchanged::default()
	);
}

#[test]
fn a_skipped_answer_fails_the_request_it_answers() {
	let (mut run, _) = Run::open(setup());
	run.respond(0, initialized(false));
	let out = run::skipped(
		&mut run.client,
		&scanned(br#"{"jsonrpc":"2.0","result":{"x":"y"},"id":1}"#),
	);
	assert_eq!(
		out.signals,
		[Signal::Failure(FailureKind::Crash, run::TOO_LONG_ANSWER.into())]
	);
}

/// A line that is not a JSON object is answered as an unreadable request,
/// and one that is no message the client knows is answered by its id.
#[test]
fn a_malformed_line_is_answered_as_unreadable() {
	let mut run = working(false);
	for (line, id, code) in [
		("{not json", Value::Null, -32700),
		("[1, 2]", Value::Null, -32600),
		(r#"{"jsonrpc": "2.0", "id": "x", "params": {}}"#, json!("x"), -32600),
	] {
		let out = run.client.read(line);
		assert!(out.signals.is_empty(), "{line}: {:?}", out.signals);
		let answers: Vec<Value> = out
			.lines
			.iter()
			.map(|line| serde_json::from_str(line).unwrap())
			.collect();
		assert_eq!(answers.len(), 1, "{line}");
		assert_eq!(
			(&answers[0]["id"], &answers[0]["error"]["code"]),
			(&id, &json!(code)),
			"{line}"
		);
	}
}
