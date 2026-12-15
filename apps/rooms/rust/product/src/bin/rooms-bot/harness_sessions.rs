//! Which harness session continues each conversation, kept under the name of
//! the harness that made it so a change of `--harness` never hands one harness
//! another's session id. A bot runs one harness, so remembering a session
//! forgets every other harness's, and a bot changed back to an earlier harness
//! starts its conversations over. The conversations it holds are the ones
//! [`super::conversations`] keeps.
//!
//! Each saved session keeps the settings a member chose in it beside its id,
//! so they last exactly as long as the id does. A choice made before its
//! session's id is saved waits here until the id is.
use super::{
	error::Error,
	harness::{Chosen, chosen::Invalid},
	rooms::{ConversationId, Scope},
	store::Store,
	thread_words::ThreadWords,
};
use rooms_application::agents::thread::{MAX_SETTINGS, Set};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, VecDeque};

const FILE: &str = "sessions.json";
pub(super) const SHARED_FILE: &str = "shared-session.json";
/// Escaped conversation stems never contain a bare tilde.
pub const SHARED_STEM: &str = "~agent";
/// The largest session map the bot writes or reads: one harness's session
/// for every kept conversation, at the widest harness name, conversation ids,
/// and session ids. A test fills every bound to prove it.
const MAX_STORE_BYTES: usize = 16 * 1024 * 1024;
/// The most sessions whose chosen settings wait for their id to be saved.
/// A session's entry waits until its id is saved, or forever when the turn
/// that opened it fails before saving it, so only this bound holds them, and
/// past it the oldest is dropped and logged.
const MAX_UNSAVED_CHOICES: usize = 16;
/// What to do with a session map the bot cannot read.
const START_FRESH: &str = "To start every conversation's agent session over, move sessions.json aside as a backup \
	 and restart";

/// A conversation's saved session: its id, the private scope it was saved
/// under, and the settings a member chose in it.
#[derive(Clone, Serialize)]
#[serde(into = "Stored")]
struct Saved {
	id: String,
	scope: Option<Scope>,
	chosen: Chosen,
}

/// A saved session as the bot writes it: a bare id when that is all it
/// holds, or the id with what it was saved with.
#[derive(Serialize)]
#[serde(untagged)]
enum Stored {
	Id(String),
	Saved {
		id: String,
		#[serde(skip_serializing_if = "Option::is_none")]
		scope: Option<Scope>,
		#[serde(skip_serializing_if = "Chosen::is_empty")]
		chosen: Chosen,
	},
}

/// A saved session as the bot reads it. Its choices decode as a plain list
/// first, so a list past a thread's bounds is refused with its own cause.
#[derive(Deserialize)]
#[serde(untagged)]
enum Read {
	Id(String),
	Saved {
		id: String,
		#[serde(default)]
		scope: Option<Scope>,
		#[serde(default)]
		chosen: Vec<Set>,
	},
}

impl Read {
	fn id(&self) -> &str {
		match self {
			Self::Id(id) | Self::Saved { id, .. } => id,
		}
	}
}

impl TryFrom<Read> for Saved {
	type Error = Invalid;

	fn try_from(read: Read) -> Result<Self, Invalid> {
		Ok(match read {
			Read::Id(id) => Self {
				id,
				scope: None,
				chosen: Chosen::default(),
			},
			Read::Saved { id, scope, chosen } => Self {
				id,
				scope,
				chosen: Chosen::try_from(chosen)?,
			},
		})
	}
}

impl From<Saved> for Stored {
	fn from(Saved { id, scope, chosen }: Saved) -> Self {
		if scope.is_none() && chosen.is_empty() {
			Self::Id(id)
		} else {
			Self::Saved { id, scope, chosen }
		}
	}
}

/// What keeping a session's choices let go of.
#[derive(Debug, PartialEq)]
pub enum Dropped {
	/// A choice the session no longer holds.
	Choice(Set),
	/// The choices of a session whose id was never saved, pushed out by
	/// newer ones.
	Unsaved(String),
}

#[derive(Clone, Serialize)]
struct Shared {
	harness: String,
	id: String,
	grant: Option<String>,
	#[serde(skip_serializing_if = "Chosen::is_empty")]
	chosen: Chosen,
}

/// The shared session as the bot reads it, its choices a plain list first,
/// so a list past a thread's bounds is refused with its own cause.
#[derive(Deserialize)]
struct SharedRead {
	harness: String,
	id: String,
	#[serde(default)]
	grant: Option<String>,
	#[serde(default)]
	chosen: Vec<Set>,
}

impl TryFrom<SharedRead> for Shared {
	type Error = Invalid;

	fn try_from(
		SharedRead {
			harness,
			id,
			grant,
			chosen,
		}: SharedRead,
	) -> Result<Self, Invalid> {
		Ok(Self {
			harness,
			id,
			grant,
			chosen: Chosen::try_from(chosen)?,
		})
	}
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
	/// The chosen settings of sessions whose id is not saved yet, oldest
	/// first, which the id takes once it is.
	unsaved: VecDeque<(String, Chosen)>,
}

impl HarnessSessions {
	pub fn load(store: &Store) -> Result<Self, Error> {
		let unreadable = |cause: String, remedy: &str| {
			Error::Config(format!("{FILE} in the bot directory is unreadable: {cause}. {remedy}"))
		};
		let read = store
			.read_bounded::<BTreeMap<String, BTreeMap<ConversationId, Read>>>(FILE, MAX_STORE_BYTES)
			.map_err(|error| match error {
				Error::Unreadable { reason, .. } => {
					unreadable(format!("it is not the bot's session map ({reason})"), START_FRESH)
				}
				error if error.is_transient() => error,
				error => unreadable(error.to_string(), START_FRESH),
			})?;
		let conversations = read
			.unwrap_or_default()
			.into_iter()
			.map(|(harness, saved)| {
				let saved = saved.into_iter().map(|(conversation, read)| {
					let id = read.id().to_owned();
					let saved = Saved::try_from(read).map_err(|invalid| (conversation.clone(), id, invalid))?;
					Ok((conversation, saved))
				});
				Ok((harness, saved.collect::<Result<_, _>>()?))
			})
			.collect::<Result<_, (ConversationId, String, Invalid)>>()
			.map_err(|(conversation, id, invalid)| {
				let list = format!(
					"the \"chosen\" list of session {id}, under the conversation key \"{}\",",
					conversation.as_str()
				);
				let fix = match invalid {
					Invalid::TooMany => format!("remove entries from {list} until it holds at most {MAX_SETTINGS}"),
					Invalid::TooLong(_) | Invalid::Twice(_) => format!("remove that setting from {list}"),
				};
				let remedy = format!("To keep the other sessions, {fix} in {FILE}. {START_FRESH}");
				unreadable(invalid.to_string(), &remedy)
			})?;
		Ok(Self {
			conversations,
			words: ThreadWords::load(store)?,
			shared_agent: SharedSlot::default(),
			unsaved: VecDeque::new(),
		})
	}

	/// Load the shared slot only when serving with bot scope.
	pub fn load_shared(mut self, store: &Store, grant: Option<String>) -> Result<Self, Error> {
		let unreadable = |reason: String, remedy: &str| {
			Error::Config(format!(
				"{SHARED_FILE} in the bot directory is unreadable: {reason}. {remedy}Use --session-scope conversation \
				 to serve with the saved conversation sessions"
			))
		};
		let read = store
			.read_bounded::<Option<SharedRead>>(SHARED_FILE, MAX_STORE_BYTES)
			.map_err(|error| {
				let reason = match error {
					Error::Unreadable { reason, .. } => reason,
					error if error.is_transient() => return error,
					error => error.to_string(),
				};
				let remedy = format!(
					"To start a fresh shared agent session, move {SHARED_FILE} aside as a backup and restart. "
				);
				unreadable(reason, &remedy)
			})?
			.flatten();
		let saved = read.map(Shared::try_from).transpose().map_err(|invalid| {
			let remedy = format!(
				"To keep the shared agent session, remove its \"chosen\" list from {SHARED_FILE} and restart. Moving \
				 {SHARED_FILE} aside as a backup instead starts the shared agent session over. "
			);
			unreadable(invalid.to_string(), &remedy)
		})?;
		self.shared_agent = SharedSlot { grant, saved };
		Ok(self)
	}

	pub fn shared(&self, harness: &str) -> Option<&str> {
		self.shared_session(harness).map(|session| session.id.as_str())
	}

	fn shared_session(&self, harness: &str) -> Option<&Shared> {
		self.shared_agent
			.saved
			.as_ref()
			.filter(|session| session.harness == harness && session.grant == self.shared_agent.grant)
	}

	/// Save `id` as the session every conversation shares. A new id takes the
	/// choices made in it before it was saved, and none clears the session
	/// with its choices.
	pub fn keep_shared(&mut self, store: &Store, harness: &str, id: Option<&str>) -> Result<(), Error> {
		if self.shared(harness) == id {
			return Ok(());
		}
		let next = id.map(|id| Shared {
			harness: harness.into(),
			id: id.into(),
			grant: self.shared_agent.grant.clone(),
			chosen: self.unsaved_choices(id),
		});
		store.write_bounded(SHARED_FILE, &next, MAX_STORE_BYTES)?;
		self.shared_agent.saved = next;
		if let Some(id) = id {
			self.unsaved.retain(|(unsaved, _)| unsaved != id);
		}
		Ok(())
	}

	pub fn get(&self, harness: &str, conversation: &ConversationId) -> Option<&str> {
		Some(&self.conversations.get(harness)?.get(conversation)?.id)
	}

	pub fn scope(&self, harness: &str, conversation: &ConversationId) -> Option<&Scope> {
		self.conversations.get(harness)?.get(conversation)?.scope.as_ref()
	}

	/// The settings a member chose in the saved session `id` of `harness`.
	pub fn chosen(&self, harness: &str, id: &str) -> Chosen {
		let shared = self.shared_session(harness).filter(|session| session.id == id);
		let saved = || {
			let mut saved = self.conversations.get(harness)?.values();
			saved.find(|saved| saved.id == id).map(|saved| &saved.chosen)
		};
		shared
			.map(|session| &session.chosen)
			.or_else(saved)
			.cloned()
			.unwrap_or_default()
	}

	/// What a session whose id is not saved yet holds, for its id to take.
	fn unsaved_choices(&self, id: &str) -> Chosen {
		let found = self.unsaved.iter().find(|(unsaved, _)| unsaved == id);
		found.map(|(_, chosen)| chosen.clone()).unwrap_or_default()
	}

	/// Keep `chosen` as what members chose in session `id` of `harness`, and
	/// hand back what that let go of. A session whose id is not saved yet
	/// holds them until it is.
	pub fn keep_chosen(
		&mut self,
		store: &Store,
		harness: &str,
		id: &str,
		chosen: Chosen,
	) -> Result<Vec<Dropped>, Error> {
		let gone = |held: &Chosen, chosen: &Chosen| held.gone_from(chosen).cloned().map(Dropped::Choice).collect();
		if let Some(shared) = self.shared_session(harness).filter(|session| session.id == id) {
			let gone = gone(&shared.chosen, &chosen);
			let mut next = shared.clone();
			next.chosen = chosen;
			let next = Some(next);
			store.write_bounded(SHARED_FILE, &next, MAX_STORE_BYTES)?;
			self.shared_agent.saved = next;
			return Ok(gone);
		}
		let held = self.conversations.get(harness).and_then(|saved| {
			let (conversation, saved) = saved.iter().find(|(_, saved)| saved.id == id)?;
			Some((conversation.clone(), gone(&saved.chosen, &chosen)))
		});
		let Some((conversation, gone)) = held else {
			self.unsaved.retain(|(unsaved, _)| unsaved != id);
			if id.len() <= super::runner::MAX_SESSION_ID_BYTES {
				self.unsaved.push_back((id.to_owned(), chosen));
			}
			let past = self.unsaved.len().saturating_sub(MAX_UNSAVED_CHOICES);
			return Ok(self.unsaved.drain(..past).map(|(id, _)| Dropped::Unsaved(id)).collect());
		};
		self.commit(store, |next| {
			if let Some(saved) = next
				.conversations
				.get_mut(harness)
				.and_then(|saved| saved.get_mut(&conversation))
			{
				saved.chosen = chosen;
			}
		})?;
		Ok(gone)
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

	/// Save `session` as the one that continues `conversation`. The same id
	/// keeps its choices, and a new one takes the choices made in it before
	/// it was saved.
	pub fn remember_scoped(
		&mut self,
		store: &Store,
		harness: &str,
		conversation: &ConversationId,
		session: &str,
		scope: Option<&Scope>,
	) -> Result<(), Error> {
		let same = self.get(harness, conversation) == Some(session);
		if same && self.scope(harness, conversation) == scope {
			return Ok(());
		}
		let chosen = if same {
			self.chosen(harness, session)
		} else {
			self.unsaved_choices(session)
		};
		self.commit(store, |next| {
			next.conversations.retain(|name, _| name == harness);
			next.unsaved.retain(|(unsaved, _)| unsaved != session);
			next.conversations.entry(harness.to_owned()).or_default().insert(
				conversation.clone(),
				Saved {
					id: session.into(),
					scope: scope.cloned(),
					chosen,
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
mod tests;
