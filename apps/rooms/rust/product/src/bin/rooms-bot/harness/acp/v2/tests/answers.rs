use super::*;
use crate::bot::harness::acp::{answer_delivery, run::testing::parsed};
use rooms_application::live::transcript::Answer;

#[test]
fn transport_receipts_require_both_ends_to_offer_them() {
	let built_in = || Setup {
		answer_receipts: true,
		..setup()
	};
	let (mut run, opening) = Run::open(built_in());
	assert!(answer_delivery::offered(&opening["params"]));
	let written = answer_delivery::notification(12, true);
	assert_eq!(run.client.answer_written(&written), None);
	run.respond(0, initialized(false));
	assert_eq!(run.client.answer_written(&written), None);

	let mut offers = initialized(false);
	answer_delivery::offer(&mut offers);
	let (mut run, opening) = Run::open(setup());
	assert!(!answer_delivery::offered(&opening["params"]));
	run.respond(0, offers.clone());
	assert_eq!(run.client.answer_written(&written), None);

	let (mut run, _) = Run::open(built_in());
	run.respond(0, offers);
	assert_eq!(run.client.answer_written(&written), Some(Some((12, true))));
	run.respond(1, json!({"sessionId": SESSION}));
	run.inserted(2, "u1");
	run.state("running");
	let (signals, _) = run.read(json!({
		"jsonrpc": "2.0", "id": 42, "method": "elicitation/create",
		"params": {"sessionId": SESSION, "mode": "form", "message": "Which?",
			"requestedSchema": {"type": "object", "properties": {"answer": {"type": "string"}}}}
	}));
	let [
		Signal::Step(Step {
			act: Act::Ask { key, .. },
			..
		}),
	] = signals.as_slice()
	else {
		panic!("expected a held question, got {signals:?}");
	};
	let answer = Answer {
		choice: None,
		text: "this one".into(),
	};
	let (out, receipt) = run.client.reported_answer(key, Some(answer));
	let mut response = parsed(&out.lines[0]);
	assert_eq!(response["id"], 42);
	assert_eq!(response["result"]["content"]["answer"], "this one");
	assert_eq!(receipt, Some(0));
	assert_eq!(answer_delivery::take_mark(&mut response["result"]), receipt);
}
