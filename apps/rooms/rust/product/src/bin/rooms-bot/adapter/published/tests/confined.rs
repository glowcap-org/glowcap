//! A confined launch's session offers none of the adapter's commands and
//! not its `agent` setting, and refuses a change to that setting, the way
//! every session keeps the permission mode.
use super::*;

/// The agent setting as the adapter reports it.
fn agent() -> Value {
	json!({"configId": "agent", "name": "Agent", "type": "select", "currentValue": "default",
		"options": [{"value": "default", "name": "Default"}, {"value": "reviewer", "name": "Reviewer"}]})
}

/// Every report of settings a session hands on leaves the agent out when the
/// launch is confined and keeps it otherwise, every command the adapter
/// offers is dropped, and a change to the agent is refused before it
/// reaches the adapter.
#[test]
fn a_confined_session_offers_no_commands_and_no_agent() {
	let reported = || json!([mode(ASKED), model("fast"), agent()]);
	let commands = json!({"sessionUpdate": "available_commands_update",
		"availableCommands": [{"name": "plugin", "description": "Manage plugins"}]});
	for confined in [true, false] {
		let offered = if confined {
			json!([model("fast")])
		} else {
			json!([model("fast"), agent()])
		};
		let mut plug = Published::new(Ok(Launch { confined, ..launch() }));
		plug.start(&open(None, json!([]))).unwrap();
		read(&mut plug, answer(0, offering()));
		let opened = read(
			&mut plug,
			answer(1, json!({"sessionId": SESSION, "configOptions": reported()})),
		);
		let options = offered.clone();
		assert_eq!(
			opened.events,
			[Event::Opened {
				session: SESSION.into(),
				options,
				commands: None,
			}]
		);
		let changed = json!({"sessionUpdate": "config_option_update", "configOptions": reported()});
		let changed = read(&mut plug, update(SESSION, changed));
		assert_eq!(changed.events, [Event::Options(offered.clone())], "{confined}");
		let set = parsed(&plug.set(5, "model", &json!("deep")).unwrap().lines);
		let id = set[0]["id"].as_u64().unwrap();
		let settled = read(&mut plug, answer(id, json!({"configOptions": reported()})));
		assert_eq!(settled.events, [Event::Settled(5, Ok(offered))], "{confined}");
		let listed = read(&mut plug, update(SESSION, commands.clone()));
		let agent = plug.set(6, "agent", &json!("reviewer"));
		if confined {
			assert_eq!(listed.events, []);
			assert_eq!(agent, Err(Refusal::new(rpc::INVALID_PARAMS, NO_AGENT)));
		} else {
			assert_eq!(listed.events, [Event::Update(commands.clone())]);
			assert_eq!(parsed(&agent.unwrap().lines)[0]["method"], "session/set_config_option");
		}
	}
}
