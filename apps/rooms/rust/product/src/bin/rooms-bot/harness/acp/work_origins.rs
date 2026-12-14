//! How an adapter names the prompt that work came from. A bot in bot session
//! scope sends turns from several conversations to one ACP session, so each
//! turn shows only the work its own prompts started.
//! `docs/rooms/acp-conformance.md` states the contract for an adapter.
use serde_json::Value;

const OFFERS: &str = "rooms.glowcap.dev:workOrigins";
const ORIGIN: &str = "rooms.glowcap.dev:userMessageId";

/// Why a shared session refuses an adapter that names no origins.
pub const NEEDED: &str = "the ACP adapter did not declare Rooms work origins";

/// Declare in an `initialize` result that work carries its origin.
pub fn offer(initialized: &mut Value) {
	initialized["_meta"][OFFERS] = Value::Bool(true);
}

pub fn offered(initialized: &Value) -> bool {
	initialized["_meta"][OFFERS].as_bool() == Some(true)
}

/// Name `message`, the ACP messageId of the originating prompt, on a work
/// update or on an interaction request's params.
pub fn name(work: &mut Value, message: &str) {
	work["_meta"][ORIGIN] = message.into();
}

/// The origin a work update or an interaction request's params names.
pub fn of(work: &Value) -> Option<&Value> {
	work.get("_meta")?.get(ORIGIN)
}
