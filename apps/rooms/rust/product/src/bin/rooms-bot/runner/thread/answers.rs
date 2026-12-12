//! Order an answer with the turn that sent it. A standard ACP response waits
//! for its pipe write. The built-in adapter also reports the provider write.
use super::{AnswerDelivery, Event, Publisher, Writer, oneshot};
use crate::bot::{
	harness::{Act, Signal, Step},
	runner::input::WRITE_TIMEOUT,
};
use std::collections::{BTreeMap, btree_map::Entry};
use tokio::time::{Instant, timeout_at};

#[derive(Default)]
pub(super) struct Answers {
	/// A sender lives until the adapter reports this exact write, the combined
	/// write deadline expires, or the adapter exits. Every live sender holds
	/// a publisher reservation and shares its backlog bound.
	writers: BTreeMap<u64, (Instant, oneshot::Sender<bool>)>,
}

impl Answers {
	pub(super) fn written(&mut self, id: u64, written: bool) {
		if let Some((deadline, sender)) = self.writers.remove(&id) {
			let _ = sender.send(written && Instant::now() < deadline);
		}
	}

	pub(super) async fn send(
		&mut self,
		events: &Publisher,
		input: &Writer,
		lines: Vec<String>,
		signals: Vec<Signal>,
		receipt: Option<oneshot::Sender<AnswerDelivery>>,
		provider: Option<u64>,
	) {
		if lines.is_empty() {
			if let Some(receipt) = receipt {
				let _ = receipt.send(AnswerDelivery::Settled);
			}
			return;
		}
		let Some((settle, in_flight)) = events.answer().await else {
			return;
		};
		let finish = move |written| {
			let _in_flight = in_flight;
			let (signals, delivery) = if written {
				(signals, AnswerDelivery::Sent)
			} else {
				let unconfirmed: Vec<_> = signals
					.into_iter()
					.filter_map(|signal| match signal {
						Signal::Step(Step {
							act: Act::Settled { key, .. },
							within,
						}) => Some(Signal::Step(Step {
							act: Act::AnswerUnconfirmed { key },
							within,
						})),
						_ => None,
					})
					.collect();
				(unconfirmed, AnswerDelivery::Unconfirmed)
			};
			let receipt = receipt.map(|return_to| (return_to, delivery));
			let _ = settle.send(Event::Signals(signals, receipt));
		};
		let Some(provider) = provider else {
			input.confirm(lines, finish);
			return;
		};
		self.writers.retain(|_, (_, sender)| !sender.is_closed());
		let Entry::Vacant(entry) = self.writers.entry(provider) else {
			finish(false);
			return;
		};
		let (sent, reported) = oneshot::channel();
		let deadline = Instant::now() + WRITE_TIMEOUT;
		entry.insert((deadline, sent));

		let (local, wrote) = oneshot::channel();
		input.confirm(lines, move |written| {
			let _ = local.send(written);
		});
		// A receipt shares stdout with other events. Its deadline must release
		// the reservation even when the held process reaches the backlog bound
		// before it reads this notification.
		tokio::spawn(async move {
			let written = timeout_at(deadline, async {
				wrote.await.unwrap_or(false) && reported.await.unwrap_or(false)
			})
			.await
			.unwrap_or(false);
			finish(written);
		});
	}
}

#[cfg(test)]
mod tests {
	use super::*;
	use crate::bot::runner::input::writer;
	use futures_util::FutureExt;
	use std::process::Stdio;
	use tokio::{
		io::{AsyncBufReadExt, BufReader},
		process::Command,
		time::{advance, pause},
	};

	#[tokio::test]
	async fn a_provider_receipt_only_releases_its_exact_answer_once() {
		let mut child = Command::new("cat")
			.stdin(Stdio::piped())
			.stdout(Stdio::piped())
			.kill_on_drop(true)
			.spawn()
			.unwrap();
		let input = writer(child.stdin.take().unwrap());
		let mut delivered = BufReader::new(child.stdout.take().unwrap()).lines();
		let (publisher, mut events) = Publisher::channel();
		let mut answers = Answers::default();
		let send = |id| {
			(
				vec![format!("answer {id}\n")],
				vec![Signal::Step(Step::of(Act::Settled {
					key: format!("{id}"),
					answer: None,
				}))],
			)
		};

		let (lines, signals) = send(5);
		let (settle, reported) = oneshot::channel();
		answers
			.send(&publisher, &input, lines, signals, Some(settle), Some(5))
			.await;
		assert_eq!(delivered.next_line().await.unwrap().as_deref(), Some("answer 5"));
		answers.written(4, true);
		assert!(events.recv().now_or_never().is_none());
		answers.written(5, true);
		let Some(Event::Signals(_, Some((receipt, delivery)))) = events.recv().await else {
			panic!("answer was not recorded")
		};
		receipt.send(delivery).unwrap();
		assert_eq!(reported.await.unwrap(), AnswerDelivery::Sent);

		let (lines, signals) = send(6);
		let (settle, reported) = oneshot::channel();
		answers
			.send(&publisher, &input, lines, signals, Some(settle), Some(6))
			.await;
		assert_eq!(delivered.next_line().await.unwrap().as_deref(), Some("answer 6"));
		answers.written(5, true);
		assert!(events.recv().now_or_never().is_none());
		answers.written(6, false);
		unconfirmed(&mut events, "6").await;
		assert_eq!(reported.await.unwrap(), AnswerDelivery::Unconfirmed);

		let (lines, signals) = send(7);
		let (settle, reported) = oneshot::channel();
		answers
			.send(&publisher, &input, lines, signals, Some(settle), Some(7))
			.await;
		assert_eq!(delivered.next_line().await.unwrap().as_deref(), Some("answer 7"));
		pause();
		advance(WRITE_TIMEOUT).await;
		answers.written(7, true);
		unconfirmed(&mut events, "7").await;
		assert_eq!(reported.await.unwrap(), AnswerDelivery::Unconfirmed);
		assert!(events.recv().now_or_never().is_none());

		let (settle, reported) = oneshot::channel();
		answers
			.send(&publisher, &input, Vec::new(), Vec::new(), Some(settle), Some(8))
			.await;
		assert_eq!(reported.await.unwrap(), AnswerDelivery::Settled);
		assert!(events.recv().now_or_never().is_none());
		child.kill().await.unwrap();
	}

	async fn unconfirmed(events: &mut super::super::Events, key: &str) {
		let Some(Event::Signals(signals, Some((receipt, delivery)))) = events.recv().await else {
			panic!("missing failed response")
		};
		assert_eq!(
			signals,
			[Signal::Step(Step::of(Act::AnswerUnconfirmed { key: key.into() }))]
		);
		receipt.send(delivery).unwrap();
	}
}
