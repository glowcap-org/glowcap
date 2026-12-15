//! The agent must offer stdio MCP before Rooms attaches its own server.
use super::*;
use crate::bot::act;
use std::path::Path;

fn turn_environment() -> Vec<(std::ffi::OsString, std::ffi::OsString)> {
	act::turn_environment(
		Path::new("/bot"),
		Path::new("/bot/turns/room.json"),
		Path::new("/bot/home"),
		Some("room"),
	)
}

#[test]
fn rooms_stdio_needs_both_a_full_run_and_an_adapter_offer_on_every_opening() {
	use crate::bot::harness::{Permission, mcp::Server};
	for resume in [None, Some(testing::resume(OLD))] {
		for permission in [Permission::Safe, Permission::Full] {
			for offered in [false, true] {
				let (mut run, _) = Run::open(Setup {
					resume: resume.clone(),
					permission,
					rooms: Server::new(std::path::Path::new("/opt/glowcap")),
					environment: turn_environment(),
					..setup()
				});
				let mut init = initialized(false);
				if offered {
					init["capabilities"]["session"]["mcp"] = json!({"stdio": {}});
				}
				let (_, lines) = run.respond(0, init);
				let servers = &lines[0]["params"]["mcpServers"];
				if offered && permission == Permission::Full {
					assert_eq!(
						servers,
						&json!([{
							"type":"stdio","name":"glowcap_rooms","command":"/opt/glowcap","args":["apps","rooms","bot","mcp"],
							"env":[
								{"name":"GLOWCAP_ROOMS_TURN_BOT","value":"/bot"},
								{"name":"GLOWCAP_ROOMS_TURN_CONVERSATION","value":"room"},
								{"name":"GLOWCAP_ROOMS_TURN_FILE","value":"/bot/turns/room.json"},
								{"name":"GLOWCAP_ROOMS_TURN_HOME","value":"/bot/home"},
							]
						}])
					);
				} else {
					assert_eq!(servers, &json!([]));
				}
			}
		}
	}
}

#[test]
fn a_shared_agent_registration_carries_no_conversation_and_a_non_text_path_refuses_by_name() {
	use crate::bot::harness::mcp::Server;
	use std::os::unix::ffi::OsStringExt;
	let server = Server::new(Path::new("/opt/glowcap")).unwrap();
	let shared = act::turn_environment(
		Path::new("/bot"),
		Path::new("/bot/turns/~agent.json"),
		Path::new("/bot/home"),
		None,
	);
	let names: Vec<_> = server.acp(&shared).unwrap()["env"]
		.as_array()
		.unwrap()
		.iter()
		.map(|entry| entry["name"].as_str().unwrap().to_owned())
		.collect();
	assert_eq!(
		names,
		[
			"GLOWCAP_ROOMS_TURN_BOT",
			"GLOWCAP_ROOMS_TURN_FILE",
			"GLOWCAP_ROOMS_TURN_HOME"
		]
	);
	let raw = std::ffi::OsString::from_vec(vec![b'/', 0xff]);
	assert_eq!(server.acp(&[(act::TURN_BOT.into(), raw)]), Err(act::TURN_BOT));
}
