//! The thread each room conversation's agent session keeps in the room. The
//! bot mints one word per room conversation and keeps it with the
//! conversation's session, so a restart goes on in the same thread. Every
//! agent line that answers the main stream opens the thread under that word,
//! which keeps it open, or opens it again once the room let it go.
//! [`HarnessSessions`](super::harness::sessions) holds the words beside the
//! sessions, so a conversation let go loses both.
use super::{
	error::Error,
	rooms::{ConversationId, ThreadWord},
	store::Store,
};
use rooms_application::room::threads::PublicationKey;
use std::collections::BTreeMap;

const FILE: &str = "thread-words.json";
/// The largest document the bot writes or reads: a word for each kept
/// conversation at the widest conversation id.
const MAX_STORE_BYTES: usize = 16 * 1024 * 1024;

/// The private publishing authority for a new room thread.
pub fn mint() -> Result<PublicationKey, Error> {
	let mut bytes = [0; PublicationKey::BYTES];
	rooms_platform::entropy::fill(&mut bytes).map_err(|error| Error::Entropy(error.to_string()))?;
	Ok(PublicationKey::from_bytes(bytes))
}

#[derive(Clone, Default)]
pub struct ThreadWords(BTreeMap<ConversationId, String>);

impl ThreadWords {
	pub fn load(store: &Store) -> Result<Self, Error> {
		Ok(Self(store.read_bounded(FILE, MAX_STORE_BYTES)?.unwrap_or_default()))
	}

	/// The word of the thread the bot keeps in `conversation`, once it
	/// opened one.
	pub fn get(&self, conversation: &ConversationId) -> Option<ThreadWord> {
		let saved = self.0.get(conversation)?;
		// Earlier bot records carry only a word and can still route posts.
		// Their next main-stream opener acquires standing publication authority.
		PublicationKey::parse(saved)
			.map(|key| key.word())
			.or_else(|| ThreadWord::new(saved).ok())
	}

	pub fn publication(&self, conversation: &ConversationId) -> Option<PublicationKey> {
		PublicationKey::parse(self.0.get(conversation)?)
	}

	/// The word for the next main-stream opener. A legacy word had no private
	/// publication key. Its next opener starts a word that can be published.
	/// Nothing changes unless the write succeeds.
	pub fn keep(
		&mut self,
		store: &Store,
		conversation: &ConversationId,
		mint: impl FnOnce() -> Result<PublicationKey, Error>,
	) -> Result<ThreadWord, Error> {
		if let Some(key) = self.publication(conversation) {
			return Ok(key.word());
		}
		let key = mint()?;
		let word = key.word();
		let mut next = self.0.clone();
		next.insert(conversation.clone(), key.encode());
		store.write_bounded(FILE, &next, MAX_STORE_BYTES)?;
		self.0 = next;
		Ok(word)
	}

	/// Forget the thread of each conversation in `gone`.
	pub fn remove(&mut self, store: &Store, gone: &[ConversationId]) -> Result<(), Error> {
		if !gone.iter().any(|conversation| self.0.contains_key(conversation)) {
			return Ok(());
		}
		let mut next = self.0.clone();
		for conversation in gone {
			next.remove(conversation);
		}
		store.write_bounded(FILE, &next, MAX_STORE_BYTES)?;
		self.0 = next;
		Ok(())
	}
}

#[cfg(test)]
mod tests {
	use super::*;
	use rooms_testing::scratch::Scratch;

	#[test]
	fn a_conversation_keeps_one_word_that_survives_a_reload_until_it_is_let_go() {
		let dir = Scratch::create("bot-thread-words");
		let store = Store::open(&dir).unwrap();
		let conversation = ConversationId::new("c1");
		let mut words = ThreadWords::load(&store).unwrap();
		let first = words
			.keep(&store, &conversation, || {
				Ok(PublicationKey::from_bytes([1; PublicationKey::BYTES]))
			})
			.unwrap();
		assert_eq!(first, PublicationKey::from_bytes([1; PublicationKey::BYTES]).word());
		let again = words
			.keep(&store, &conversation, || panic!("a kept word is never minted again"))
			.unwrap();
		assert_eq!(again, first);
		let mut reloaded = ThreadWords::load(&store).unwrap();
		assert_eq!(reloaded.get(&conversation), Some(first));
		reloaded.remove(&store, std::slice::from_ref(&conversation)).unwrap();
		assert_eq!(ThreadWords::load(&store).unwrap().get(&conversation), None);
	}

	#[test]
	fn a_legacy_word_is_replaced_on_the_next_main_stream_opener() {
		let dir = Scratch::create("bot-legacy-thread-word");
		let store = Store::open(&dir).unwrap();
		let conversation = ConversationId::new("legacy");
		let prior = ThreadWord::from_bits(1);
		let legacy = BTreeMap::from([(conversation.clone(), prior.to_string())]);
		store.write_bounded(FILE, &legacy, MAX_STORE_BYTES).unwrap();

		let mut words = ThreadWords::load(&store).unwrap();
		assert_eq!(words.get(&conversation), Some(prior));
		assert!(words.publication(&conversation).is_none());

		let key = PublicationKey::from_bytes([2; PublicationKey::BYTES]);
		let word = key.word();
		assert_eq!(words.keep(&store, &conversation, || Ok(key)).unwrap(), word);
		assert_ne!(word, prior);
		let reloaded = ThreadWords::load(&store).unwrap();
		assert_eq!(reloaded.publication(&conversation).unwrap().word(), word);
	}
}
