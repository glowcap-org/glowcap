//! The process owner orders every event. An input receipt can fill a place
//! the owner reserved, so its transcript entry stays with the originating turn.
use super::AnswerDelivery;
use crate::bot::harness::Signal;
use std::sync::{
	Arc, OnceLock,
	atomic::{AtomicUsize, Ordering},
};
use tokio::sync::{OwnedSemaphorePermit, Semaphore, mpsc, oneshot, watch};

/// Normal shared output can wait behind the reader, one bounded batch per slot.
const TURN_BACKLOG: usize = 4;

/// While a write prevents the turn from reading, bound the events buffered
/// behind it. Ordinary startup and reopened settings have no such barrier.
pub(super) const ANSWER_BACKLOG: usize = 64;

/// What the task that holds a thread tells the turn under way.
pub(super) enum Event {
	/// The thread took the turn [`super::Command::Begin`] asked for, or could not.
	/// Every event before it belongs to an earlier turn.
	Begun { taken: bool },
	/// A new shared session lets the turn save its ID before the first prompt.
	SessionOpened(String, oneshot::Sender<()>),
	/// The turn records these signals before confirming any answer.
	Signals(Vec<Signal>, Option<(oneshot::Sender<AnswerDelivery>, AnswerDelivery)>),
	/// The turn settled. A thread that is not `ready` is closing.
	Settled {
		ready: bool,
		/// How many lines said to the thread it took since its turn began.
		taken: u64,
	},
	/// The thread has no session to cancel in.
	Uncancellable,
	/// The process ended and its group was reaped.
	Ended(Ended),
}

/// How a held process ended.
pub(super) struct Ended {
	pub(super) code: Option<i32>,
	pub(super) tail: String,
	pub(super) notes: Vec<String>,
}

enum Value {
	Event(Event),
	Written(oneshot::Receiver<Event>),
}

struct Output {
	value: Value,
	_permit: Option<OwnedSemaphorePermit>,
}

struct Pending {
	writes: AtomicUsize,
	backlog: Arc<Semaphore>,
	retiring: watch::Sender<bool>,
}

pub(super) struct InFlight(Arc<Pending>);

impl InFlight {
	/// Stop the process owner even if transcript output has reached its bound.
	/// Keep the reservation until the owner has fenced the provider.
	pub(super) async fn retire(&self, mut ended: watch::Receiver<()>) {
		self.0.retiring.send_replace(true);
		self.0.backlog.close();
		let _ = ended.changed().await;
	}
}

impl Drop for InFlight {
	fn drop(&mut self) {
		self.0.writes.fetch_sub(1, Ordering::Release);
	}
}

pub(super) struct Publisher {
	output: mpsc::UnboundedSender<Output>,
	pending: Arc<Pending>,
	turn_backlog: OnceLock<Arc<Semaphore>>,
}

impl Publisher {
	pub(super) fn channel() -> (Self, Events) {
		let (output, ready) = mpsc::unbounded_channel();
		let pending = Arc::new(Pending {
			writes: AtomicUsize::new(0),
			backlog: Arc::new(Semaphore::new(ANSWER_BACKLOG)),
			retiring: watch::channel(false).0,
		});
		(
			Self {
				output,
				pending,
				turn_backlog: OnceLock::new(),
			},
			Events { ready, writing: None },
		)
	}

	/// A shared run has a turn consuming events. An idle reopen for a
	/// setting may still be waiting on reports with no turn to read output.
	pub(super) fn bound_turn(&self) {
		self.turn_backlog.get_or_init(|| Arc::new(Semaphore::new(TURN_BACKLOG)));
	}

	async fn permit(&self) -> Option<Option<OwnedSemaphorePermit>> {
		if *self.pending.retiring.borrow() {
			return None;
		}
		let backlog = if self.pending.writes.load(Ordering::Acquire) == 0 {
			let Some(backlog) = self.turn_backlog.get() else {
				return Some(None);
			};
			backlog
		} else {
			&self.pending.backlog
		};
		tokio::select! {
			() = self.output.closed() => None,
			permit = backlog.clone().acquire_owned() => permit.ok().map(Some),
		}
	}

	pub(super) async fn tell(&self, event: Event) {
		if let Some(permit) = self.permit().await {
			let _ = self.output.send(Output {
				value: Value::Event(event),
				_permit: permit,
			});
		}
	}

	pub(super) fn retirement(&self) -> watch::Receiver<bool> {
		self.pending.retiring.subscribe()
	}

	/// The last event may follow a full backlog. It has a fixed extra slot,
	/// since the owner must be able to finish before an answer can settle.
	pub(super) fn ended(&self, ended: Ended) {
		let _ = self.output.send(Output {
			value: Value::Event(Event::Ended(ended)),
			_permit: None,
		});
	}

	pub(super) async fn answer(&self) -> Option<(oneshot::Sender<Event>, InFlight)> {
		let permit = self.permit().await?;
		let (settle, writing) = oneshot::channel();
		self.pending.writes.fetch_add(1, Ordering::Release);
		let held = InFlight(self.pending.clone());
		self.output
			.send(Output {
				value: Value::Written(writing),
				_permit: permit,
			})
			.ok()?;
		Some((settle, held))
	}
}

pub(super) struct Events {
	ready: mpsc::UnboundedReceiver<Output>,
	writing: Option<oneshot::Receiver<Event>>,
}

impl Events {
	#[cfg(test)]
	pub(super) fn len(&self) -> usize {
		self.ready.len() + usize::from(self.writing.is_some())
	}

	/// Cancel-safe: a select branch can stop awaiting an answer. Keep its
	/// reserved event in order until the writer confirms or drops it.
	pub(super) async fn recv(&mut self) -> Option<Event> {
		loop {
			if let Some(waiting) = &mut self.writing {
				let written = waiting.await;
				self.writing = None;
				if let Ok(event) = written {
					return Some(event);
				}
			}
			match self.ready.recv().await?.value {
				Value::Event(event) => return Some(event),
				Value::Written(writing) => self.writing = Some(writing),
			}
		}
	}
}

#[cfg(test)]
mod tests {
	use super::*;

	#[tokio::test]
	async fn terminal_stdout_cannot_overtake_the_answer_in_its_turn() {
		use futures_util::FutureExt;
		let (output, mut events) = Publisher::channel();
		let (settle, writing) = output.answer().await.unwrap();
		output.tell(Event::Settled { ready: true, taken: 0 }).await;
		assert!(
			events.recv().now_or_never().is_none(),
			"terminal event overtook the answer"
		);
		settle
			.send(Event::Signals(vec![Signal::Final("answer delivered".into())], None))
			.ok()
			.unwrap();
		drop(writing);
		assert!(matches!(events.recv().await, Some(Event::Signals(_, _))));
		assert!(matches!(events.recv().await, Some(Event::Settled { .. })));
	}

	#[tokio::test]
	async fn shared_output_without_an_answer_waits_for_its_reader_and_releases_on_close() {
		use futures_util::FutureExt;
		let (output, mut events) = Publisher::channel();
		output.bound_turn();
		for _ in 0..TURN_BACKLOG {
			output.tell(Event::Uncancellable).await;
		}
		let mut next = std::pin::pin!(output.tell(Event::Begun { taken: true }));
		assert!(next.as_mut().now_or_never().is_none());
		assert!(matches!(events.recv().await, Some(Event::Uncancellable)));
		next.await;
		assert_eq!(events.len(), TURN_BACKLOG);

		let mut blocked = std::pin::pin!(output.tell(Event::Uncancellable));
		assert!(blocked.as_mut().now_or_never().is_none());
		drop(events);
		blocked.await;
	}

	#[tokio::test]
	async fn a_blocked_answer_bounds_live_output_until_the_turn_closes() {
		use futures_util::FutureExt;
		let (output, events) = Publisher::channel();
		let (_settle, _writing) = output.answer().await.unwrap();
		for _ in 0..ANSWER_BACKLOG {
			output.tell(Event::Uncancellable).await;
		}
		assert!(output.tell(Event::Uncancellable).now_or_never().is_none());
		drop(events);
		output.tell(Event::Uncancellable).await;
	}

	#[tokio::test]
	async fn retirement_unblocks_the_process_owner_before_the_answer_settles() {
		use futures_util::FutureExt;
		let (output, mut events) = Publisher::channel();
		let (settle, writing) = output.answer().await.unwrap();
		for _ in 0..ANSWER_BACKLOG {
			output.tell(Event::Uncancellable).await;
		}
		let mut blocked = std::pin::pin!(output.tell(Event::Uncancellable));
		assert!(blocked.as_mut().now_or_never().is_none());

		let (ended, fenced) = watch::channel(());
		let mut retirement = std::pin::pin!(writing.retire(fenced));
		assert!(retirement.as_mut().now_or_never().is_none());
		blocked.await;
		output.ended(Ended {
			code: None,
			tail: String::new(),
			notes: Vec::new(),
		});
		assert!(events.recv().now_or_never().is_none());
		drop(ended);
		retirement.await;
		settle.send(Event::Signals(Vec::new(), None)).ok().unwrap();
		assert!(matches!(events.recv().await, Some(Event::Signals(..))));
		for _ in 0..ANSWER_BACKLOG {
			assert!(matches!(events.recv().await, Some(Event::Uncancellable)));
		}
		assert!(matches!(events.recv().await, Some(Event::Ended(_))));
	}
}
