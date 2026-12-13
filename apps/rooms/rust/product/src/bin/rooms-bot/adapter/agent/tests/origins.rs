//! The origin the agent gives the harness's work in a session several
//! conversations share.
use super::*;

/// Work and a question name the prompt the harness last drew into the work
/// under way. Work that began with no prompt, as an extension's can, names
/// none until a prompt joins it, and none once it ends.
#[test]
fn work_names_the_prompt_it_came_from() {
	let said = || Event::Update(json!({"sessionUpdate": "agent_message_chunk", "messageId": "m1"}));
	let ask = || Event::Ask {
		key: "d1".into(),
		method: "elicitation/create",
		params: json!({"mode": "form"}),
	};
	let mut agent = opened(None);
	let unprompted = harness(&mut agent, [Event::Working, said()]);
	assert_eq!(
		unprompted[1]["params"]["update"]["sessionUpdate"],
		"agent_message_chunk"
	);
	assert_eq!(work_origins::of(&unprompted[1]["params"]["update"]), None);

	agent.client(&prompt(5, "first"));
	let joined = harness(&mut agent, [Event::Taken(1), said(), ask()]);
	assert_eq!(
		work_origins::of(&joined[0]["params"]["update"]),
		None,
		"the echo is the prompt"
	);
	assert_eq!(joined[1]["result"]["messageId"], "u1");
	assert_eq!(work_origins::of(&joined[2]["params"]["update"]), Some(&json!("u1")));
	assert_eq!(joined[3]["method"], "elicitation/create");
	assert_eq!(work_origins::of(&joined[3]["params"]), Some(&json!("u1")));

	agent.client(&prompt(6, "also"));
	let token = agent.plug.prompts[1].0;
	let steered = harness(&mut agent, [Event::Taken(token), said(), Event::Idle(Stop::EndTurn)]);
	let also = json!(format!("u{token}"));
	assert_eq!(steered[1]["result"]["messageId"], also);
	assert_eq!(work_origins::of(&steered[2]["params"]["update"]), Some(&also));
	assert_eq!(steered[3]["params"]["update"]["state"], "idle");
	assert_eq!(work_origins::of(&steered[3]["params"]["update"]), None);
	let after = harness(&mut agent, [Event::Working, said()]);
	assert_eq!(work_origins::of(&after[1]["params"]["update"]), None);
}
