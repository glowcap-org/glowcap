//! What the bot reads from an ACP adapter's `initialize` answer and gives
//! the session it opens. The bot's client checks a published adapter's
//! answer with these words, and so does the plug of the bot's own adapter
//! that speaks to a published adapter for it.
use serde_json::{Value, json};

/// The protocol version the bot speaks, as client and as agent.
pub(crate) const VERSION: u64 = 2;

/// Why a session cannot open on an adapter whose answer offers none.
pub(crate) const NO_SESSIONS: &str = "the adapter offers no sessions";

/// Why a session cannot open with the bot's instructions on an adapter that
/// takes none.
pub(crate) const NO_SYSTEM_PROMPT: &str = "the adapter takes no system prompt, which the bot gives every turn";

/// Why a check-in cannot open on an adapter that cannot replace its agent's
/// instructions with the bot's.
pub(crate) const NO_SYSTEM_OVERRIDE: &str =
	"the adapter cannot replace its agent's system prompt, which a scheduled check-in needs";

/// Why an opened session cannot be used when its answer names no id.
pub(crate) const NO_SESSION_ID: &str = "the adapter opened a session with no id";

/// What an adapter's `initialize` answer offers a session.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub(crate) struct Offers {
	/// Whether a session takes the bot's system prompt.
	pub(crate) system_prompt: bool,
	/// Whether that prompt may replace the agent's own instructions.
	pub(crate) system_override: bool,
	/// Whether a session starts the MCP servers it is given over stdio.
	pub(crate) stdio: bool,
	/// Whether a prompt can steer work under way, by prompt delivery's
	/// `steer`.
	pub(crate) steer: bool,
}

impl Offers {
	/// What `initialized` offers, or why it offers no sessions.
	pub(crate) fn of(initialized: &Value) -> Result<Self, &'static str> {
		let offered = |pointer: &str| initialized.pointer(pointer).is_some_and(Value::is_object);
		if !offered("/capabilities/session") {
			return Err(NO_SESSIONS);
		}
		Ok(Self {
			system_prompt: offered("/capabilities/session/systemPrompt"),
			system_override: offered("/capabilities/session/systemPrompt/mode/override"),
			stdio: offered("/capabilities/session/mcp/stdio"),
			steer: offered("/capabilities/session/prompt/delivery/steer"),
		})
	}
}

/// How the bot names itself, as a client, in `initialize`.
pub(crate) fn info() -> Value {
	json!({"name": "rooms-bot", "version": env!("CARGO_PKG_VERSION")})
}

/// Why an adapter that answered `initialize` with `initialized` does not
/// speak [`VERSION`].
pub(crate) fn version(initialized: &Value) -> Result<(), String> {
	let named = initialized.get("protocolVersion").and_then(Value::as_u64);
	if named == Some(VERSION) {
		return Ok(());
	}
	let named = named.map_or_else(|| "no version".to_owned(), |named| format!("version {named}"));
	Err(format!(
		"the adapter speaks ACP {named}, and the bot speaks version {VERSION}"
	))
}

/// The `systemPrompt` of a session request that appends `text` to the
/// agent's own instructions, or replaces them with it when `replace`.
pub(crate) fn system_prompt(text: &str, replace: bool) -> Value {
	let mode = if replace { "override" } else { "append" };
	json!({"mode": mode, "content": [{"type": "text", "text": text}]})
}
