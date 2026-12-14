//! The agent must offer stdio MCP before Rooms attaches its own server.
use super::*;

#[test]
fn rooms_stdio_needs_both_a_full_run_and_an_adapter_offer_on_every_opening() {
	use crate::bot::harness::{Permission, mcp::Server};
	for resume in [None, Some(OLD.to_owned())] {
		for permission in [Permission::Safe, Permission::Full] {
			for offered in [false, true] {
				let (mut run, _) = Run::open(Setup {
					resume: resume.clone(),
					permission,
					rooms: Server::new(std::path::Path::new("/opt/glowcap")),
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
						&json!([{"type":"stdio","name":"glowcap_rooms","command":"/opt/glowcap","args":["apps","rooms","bot","mcp"]}])
					);
				} else {
					assert_eq!(servers, &json!([]));
				}
			}
		}
	}
}
