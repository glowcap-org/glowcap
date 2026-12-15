//! The child sessions the relay passes on: which it knows, and how many it
//! holds.
use super::*;
use crate::bot::harness::acp::bounds::MAX_SUBAGENTS;

/// Only the session's own announcements admit a child. A child's
/// announcement passes on as its update, and the child it names stays
/// unknown, so that child's updates are dropped.
#[test]
fn a_child_of_a_child_is_not_admitted() {
	let mut plug = opened();
	let announce = |child: &str| json!({"sessionUpdate": "subagent_update", "sessionId": child});
	read(&mut plug, update(SESSION, announce("child")));
	assert_eq!(
		read(&mut plug, update("child", announce("grandchild"))).events,
		[Event::ChildUpdate {
			session: "child".into(),
			update: announce("grandchild")
		}]
	);
	let said = json!({"sessionUpdate": "agent_message_chunk", "messageId": "g1"});
	assert_eq!(read(&mut plug, update("grandchild", said)).events, []);
}

/// The plug holds the children the bound allows. A new child forgets the
/// oldest whose work no longer runs, as its own state or its parent's mirror
/// says, and is refused while every child held still runs. A forgotten or
/// refused child's update is dropped.
#[test]
fn a_new_child_forgets_the_oldest_done_and_is_refused_while_all_run() {
	let mut plug = opened();
	let announce = |plug: &mut Published, child: &str, state: &str| {
		let announced = json!({"sessionUpdate": "subagent_update", "sessionId": child, "state": {"state": state}});
		read(plug, update(SESSION, announced));
	};
	for child in 0..MAX_SUBAGENTS {
		announce(&mut plug, &format!("c{child}"), "running");
	}
	let said = json!({"sessionUpdate": "agent_message_chunk", "messageId": "m"});
	let heard = |plug: &mut Published, child: &str| read(plug, update(child, said.clone())).events.len();
	announce(&mut plug, "late", "running");
	assert_eq!(heard(&mut plug, "late"), 0, "every child held runs");
	assert_eq!(heard(&mut plug, "c0"), 1);
	// The child's own state says it is idle, which no mirror repeated.
	read(
		&mut plug,
		update("c1", json!({"sessionUpdate": "state_update", "state": "idle"})),
	);
	announce(&mut plug, "c0", "idle");
	announce(&mut plug, "new", "running");
	assert_eq!(heard(&mut plug, "c0"), 0, "the oldest done is forgotten");
	assert_eq!(heard(&mut plug, "c1"), 1, "a younger one stays");
	assert_eq!(heard(&mut plug, "new"), 1);
}
