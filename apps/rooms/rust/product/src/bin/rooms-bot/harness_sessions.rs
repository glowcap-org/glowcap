//! Which harness session continues each conversation, kept under the name of
//! the harness that made it so a change of `--harness` never hands one harness
//! another's session id. A bot runs one harness, so remembering a session
//! forgets every other harness's, and a bot changed back to an earlier harness
//! starts its conversations over. The conversations it holds are the ones
//! [`super::conversations`] keeps.
use super::{error::Error, rooms::ConversationId, store::Store, thread_words::ThreadWords};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

const FILE: &str = "sessions.json";
pub(super) const SHARED_FILE: &str = "shared-session.json";
/// Escaped conversation stems never contain a bare tilde.
pub const SHARED_STEM: &str = "~agent";
/// The largest session map the bot writes or reads: one harness's session
/// for every kept conversation, at the widest harness name, conversation ids,
/// and session ids. A test fills every bound to prove it.
const MAX_STORE_BYTES: usize = 16 * 1024 * 1024;

#[derive(Clone, serde::Serialize, serde::Deserialize)]
#[serde(untagged)]
enum Saved {
	Id(String),
	Private { id: String, scope: super::rooms::Scope },
}

#[derive(Clone, Serialize, Deserialize)]
struct Shared {
	harness: String,
	id: String,
	#[serde(default)]
	grant: Option<String>,
}

#[derive(Clone, Default)]
struct SharedSlot {
	/// The fingerprint of the link this serve actually uses. The process
	/// stand-in has no link.
	grant: Option<String>,
	saved: Option<Shared>,
}

#[derive(Clone, Default)]
pub struct HarnessSessions {
	conversations: BTreeMap<String, BTreeMap<ConversationId, Saved>>,
	pub words: ThreadWords,
	shared_agent: SharedSlot,
}

impl HarnessSessions {
	pub fn load(store: &Store) -> Result<Self, Error> {
		Ok(Self {
			conversations: store.read_bounded(FILE, MAX_STORE_BYTES)?.unwrap_or_default(),
			words: ThreadWords::load(store)?,
			shared_agent: SharedSlot::default(),
		})
	}

	/// Load the shared slot only when serving with bot scope.
	pub fn load_shared(mut self, store: &Store, grant: Option<String>) -> Result<Self, Error> {
		let saved = store
			.read_bounded::<Option<Shared>>(SHARED_FILE, MAX_STORE_BYTES)
			.map_err(|error| {
				let reason = match error {
					Error::Unreadable { reason, .. } => reason,
					error if error.is_transient() => return error,
					error => error.to_string(),
				};
				Error::Config(format!(
					"{SHARED_FILE} in the bot directory is unreadable: {reason}. To start a fresh shared agent session, \
					 move {SHARED_FILE} aside as a backup and restart. Use --session-scope conversation to serve with \
					 the saved conversation sessions"
				))
			})?
			.flatten();
		self.shared_agent = SharedSlot { grant, saved };
		Ok(self)
	}

	pub fn shared(&self, harness: &str) -> Option<&str> {
		self.shared_agent
			.saved
			.as_ref()
			.filter(|session| session.harness == harness && session.grant == self.shared_agent.grant)
			.map(|session| session.id.as_str())
	}

	pub fn keep_shared(&mut self, store: &Store, harness: &str, id: Option<&str>) -> Result<(), Error> {
		if self.shared(harness) == id {
			return Ok(());
		}
		let next = id.map(|id| Shared {
			harness: harness.into(),
			id: id.into(),
			grant: self.shared_agent.grant.clone(),
		});
		store.write_bounded(SHARED_FILE, &next, MAX_STORE_BYTES)?;
		self.shared_agent.saved = next;
		Ok(())
	}

	pub fn get(&self, harness: &str, conversation: &ConversationId) -> Option<&str> {
		Some(match self.conversations.get(harness)?.get(conversation)? {
			Saved::Id(id) | Saved::Private { id, .. } => id,
		})
	}

	pub fn scope(&self, harness: &str, conversation: &ConversationId) -> Option<&super::rooms::Scope> {
		match self.conversations.get(harness)?.get(conversation)? {
			Saved::Private { scope, .. } => Some(scope),
			Saved::Id(_) => None,
		}
	}

	/// Write the changed map, and keep it only once the write succeeds. A map
	/// that would outgrow the size the bot reads back is refused before any
	/// write.
	fn commit(&mut self, store: &Store, change: impl FnOnce(&mut Self)) -> Result<(), Error> {
		let mut next = self.clone();
		change(&mut next);
		next.conversations.retain(|_, map| !map.is_empty());
		store.write_bounded(FILE, &next.conversations, MAX_STORE_BYTES)?;
		*self = next;
		Ok(())
	}

	/// Remember the session a turn ended with.
	#[cfg(test)]
	pub fn remember(
		&mut self,
		store: &Store,
		harness: &str,
		conversation: &ConversationId,
		session: &str,
	) -> Result<(), Error> {
		self.remember_scoped(store, harness, conversation, session, None)
	}

	pub fn remember_scoped(
		&mut self,
		store: &Store,
		harness: &str,
		conversation: &ConversationId,
		session: &str,
		scope: Option<&super::rooms::Scope>,
	) -> Result<(), Error> {
		if self.get(harness, conversation) == Some(session) && self.scope(harness, conversation) == scope {
			return Ok(());
		}
		self.commit(store, |next| {
			next.conversations.retain(|name, _| name == harness);
			next.conversations.entry(harness.to_owned()).or_default().insert(
				conversation.clone(),
				match scope {
					Some(scope) => Saved::Private {
						id: session.into(),
						scope: scope.clone(),
					},
					None => Saved::Id(session.into()),
				},
			);
		})
	}

	/// Forget a session the harness can no longer continue.
	pub fn forget(&mut self, store: &Store, harness: &str, conversation: &ConversationId) -> Result<(), Error> {
		if self.get(harness, conversation).is_none() {
			return Ok(());
		}
		self.commit(store, |next| {
			if let Some(map) = next.conversations.get_mut(harness) {
				map.remove(conversation);
			}
		})
	}

	/// Forget every harness's session of each conversation in `gone`, and the
	/// thread it kept.
	pub fn forget_all(&mut self, store: &Store, gone: &[ConversationId]) -> Result<(), Error> {
		self.words.remove(store, gone)?;
		let holds =
			|map: &BTreeMap<ConversationId, Saved>| gone.iter().any(|conversation| map.contains_key(conversation));
		if !self.conversations.values().any(holds) {
			return Ok(());
		}
		self.commit(store, |next| {
			for map in next.conversations.values_mut() {
				for conversation in gone {
					map.remove(conversation);
				}
			}
		})
	}
}

#[cfg(test)]
mod tests {
	use super::*;
	use rooms_testing::scratch::Scratch;

	#[test]
	fn remembering_a_session_forgets_every_other_harnesss() {
		let dir = Scratch::create("bot-sessions-one-harness");
		let store = Store::open(&dir).unwrap();
		let (first, second) = (ConversationId::new("c1"), ConversationId::new("c2"));
		let mut sessions = HarnessSessions::load(&store).unwrap();
		sessions.remember(&store, "claude", &first, "s1").unwrap();
		sessions.remember(&store, "pi", &second, "s2").unwrap();
		let again = HarnessSessions::load(&store).unwrap();
		assert_eq!(again.get("claude", &first), None);
		assert_eq!(again.get("pi", &second), Some("s2"));
	}

	#[test]
	fn sessions_are_kept_per_harness_and_survive_a_reload() {
		let dir = Scratch::create("bot-sessions");
		let store = Store::open(&dir).unwrap();
		let conversation = ConversationId::new("c1");
		let mut sessions = HarnessSessions::load(&store).unwrap();
		sessions.remember(&store, "claude", &conversation, "s1").unwrap();
		assert_eq!(sessions.get("codex", &conversation), None);
		let mut again = HarnessSessions::load(&store).unwrap();
		assert_eq!(again.get("claude", &conversation), Some("s1"));
		again.forget(&store, "claude", &conversation).unwrap();
		assert_eq!(
			HarnessSessions::load(&store).unwrap().get("claude", &conversation),
			None
		);
	}

	#[test]
	fn a_map_past_the_size_the_bot_reads_back_is_refused_before_any_write() {
		let dir = Scratch::create("bot-sessions-large");
		let store = Store::open(&dir).unwrap();
		let mut sessions = HarnessSessions::default();
		sessions
			.conversations
			.entry("claude".into())
			.or_default()
			.insert(ConversationId::new("c1"), Saved::Id("s".repeat(MAX_STORE_BYTES)));
		let result = sessions.remember(&store, "claude", &ConversationId::new("c2"), "s");
		assert!(matches!(
			result,
			Err(Error::TooLarge { ref file, .. }) if file == FILE
		));
		assert!(!dir.join("sessions.json").exists());
	}

	#[test]
	fn the_widest_harness_at_every_kept_conversation_stays_under_the_size_it_reads_back() {
		use rooms_application::content::session::workspace::MAX_ID_UNITS;
		let mut sessions = HarnessSessions::default();
		let widest = crate::bot::harness::names().max_by_key(|name| name.len());
		if let Some(harness) = widest {
			let map = sessions.conversations.entry(harness.into()).or_default();
			for n in 0..crate::bot::conversations::MAX_CONVERSATIONS {
				let id = format!("{n:04}{}", "\u{1}".repeat(MAX_ID_UNITS - 4));
				map.insert(
					ConversationId::new(id.clone()),
					Saved::Private {
						id: "\"".repeat(crate::bot::runner::MAX_SESSION_ID_BYTES),
						scope: serde_json::from_value(serde_json::json!({
							"kind": "direct", "grant": "0".repeat(64),
							"conversation": id, "target":"f".repeat(64),
						}))
						.unwrap(),
					},
				);
			}
		}
		let bytes = crate::bot::store::encode(FILE, &sessions.conversations, MAX_STORE_BYTES)
			.unwrap()
			.len();
		assert!(bytes <= MAX_STORE_BYTES, "{bytes} bytes");
	}
}
