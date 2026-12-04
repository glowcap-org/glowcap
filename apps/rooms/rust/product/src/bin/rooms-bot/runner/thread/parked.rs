//! The threads that wait between their conversations' turns, at most
//! [`MAX_LIVE_THREADS`] of them. A thread past that bound, the one whose turn
//! ended longest ago, is let go and closes in its conversation's working
//! directory.
use super::{Live, MAX_LIVE_THREADS};
use crate::bot::rooms::{ConversationId, Handle};
use std::collections::BTreeMap;
use tokio::task::JoinHandle;

/// A live thread waiting for its conversation's next turn.
pub struct Parked {
	conversation: ConversationId,
	/// The system prompt its session opened with.
	pub system: String,
	pub live: Live,
	/// The object the thread is shown as, which each turn on it links.
	pub shown: Option<Handle>,
	/// When its last turn ended, on the table's own clock.
	used: u64,
}

/// The threads waiting between turns, by the data stem of the conversation
/// scope each holds.
#[derive(Default)]
pub struct Threads {
	parked: BTreeMap<String, Parked>,
	/// Threads let go of past the bound, still closing in their
	/// conversations' working directories.
	closing: Vec<(ConversationId, JoinHandle<()>)>,
	clock: u64,
}

impl Threads {
	/// The thread waiting for the turn of `stem`, when its process still
	/// runs.
	pub fn take(&mut self, stem: &str) -> Option<Parked> {
		let parked = self.parked.remove(stem)?;
		(!parked.live.task.is_finished()).then_some(parked)
	}

	/// Whether a thread waits for the next turn of `stem` and its process
	/// still runs.
	pub fn holds(&self, stem: &str) -> bool {
		self.parked
			.get(stem)
			.is_some_and(|parked| !parked.live.task.is_finished())
	}

	/// Keep `live`, shown as `shown`, for the next turn of `stem`, and close
	/// the threads past [`MAX_LIVE_THREADS`] whose turns ended longest ago.
	pub fn put(
		&mut self,
		stem: String,
		conversation: ConversationId,
		system: String,
		live: Live,
		shown: Option<Handle>,
	) {
		self.clock += 1;
		self.parked.insert(
			stem,
			Parked {
				conversation,
				system,
				live,
				shown,
				used: self.clock,
			},
		);
		self.parked.retain(|_, parked| !parked.live.task.is_finished());
		self.closing.retain(|(_, task)| !task.is_finished());
		while self.parked.len() > MAX_LIVE_THREADS {
			let Some(oldest) = self
				.parked
				.iter()
				.min_by_key(|(_, parked)| parked.used)
				.map(|(stem, _)| stem.clone())
			else {
				break;
			};
			if let Some(parked) = self.parked.remove(&oldest) {
				self.closing.push((parked.conversation, parked.live.release()));
			}
		}
	}

	/// The conversations whose threads still run, which must keep their
	/// working directories.
	pub fn conversations(&self) -> impl Iterator<Item = &ConversationId> {
		let parked = self
			.parked
			.values()
			.map(|parked| (&parked.conversation, &parked.live.task));
		let closing = self.closing.iter().map(|(conversation, task)| (conversation, task));
		parked
			.chain(closing)
			.filter(|(_, task)| !task.is_finished())
			.map(|(conversation, _)| conversation)
	}

	/// Let go of every thread, so each closes, and hand back what finishes
	/// once they all have.
	pub fn close_all(&mut self) -> Vec<JoinHandle<()>> {
		let mut all: Vec<_> = std::mem::take(&mut self.closing)
			.into_iter()
			.map(|(_, task)| task)
			.collect();
		all.extend(
			std::mem::take(&mut self.parked)
				.into_values()
				.map(|parked| parked.live.release()),
		);
		all
	}
}
