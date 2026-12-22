//! Order an answer with the turn that sent it. A standard ACP response waits
//! for its pipe write. The built-in adapter reports its independent receipt.
use super::{AnswerDelivery, Event, Publisher, Writer, oneshot, watch};
use crate::bot::{
	harness::{Act, Signal, Step},
	runner::{input::WRITE_TIMEOUT, receipts::Receipts},
};
use tokio::time::{Instant, timeout_at};

pub(super) struct Answers {
	receipts: Option<Receipts>,
	ended: watch::Receiver<()>,
}

impl Answers {
	pub(super) fn new(receipts: Option<Receipts>, ended: watch::Receiver<()>) -> Self {
		Self { receipts, ended }
	}

	pub(super) async fn send(
		&self,
		events: &Publisher,
		input: &Writer,
		lines: Vec<String>,
		signals: Vec<Signal>,
		receipt: Option<oneshot::Sender<AnswerDelivery>>,
		provider: Option<u64>,
	) {
		if lines.is_empty() {
			if signals.is_empty() {
				if let Some(receipt) = receipt {
					let _ = receipt.send(AnswerDelivery::Settled);
				}
			} else {
				// An answer that settles its request and writes nothing, such as
				// one that moves a form to its next question, is taken once the
				// turn records it, as a written answer is once its write is.
				let taken = receipt.map(|return_to| (return_to, AnswerDelivery::Sent));
				events.tell(Event::Signals(signals, taken)).await;
			}
			return;
		}
		let Some((settle, in_flight)) = events.answer().await else {
			return;
		};
		let finish = move |written, _in_flight| {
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
			input.confirm(lines, move |written| finish(written, in_flight));
			return;
		};
		let deadline = Instant::now() + WRITE_TIMEOUT;
		let Some(reported) = self
			.receipts
			.as_ref()
			.and_then(|receipts| receipts.wait(provider, deadline))
		else {
			finish(false, in_flight);
			return;
		};

		let (local, wrote) = oneshot::channel();
		input.confirm(lines, move |written| {
			let _ = local.send(written);
		});
		let ended = self.ended.clone();
		tokio::spawn(async move {
			let reported = timeout_at(deadline, async {
				if !wrote.await.unwrap_or(false) {
					return None;
				}
				reported.await.ok()
			})
			.await
			.ok()
			.flatten();
			if reported.is_none() {
				// The provider may otherwise see the answer after we release
				// the ordered transcript, which lets its output drain again.
				in_flight.retire(ended).await;
			}
			finish(reported.unwrap_or(false), in_flight);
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
		io::{AsyncBufReadExt, AsyncWriteExt, BufReader},
		process::Command,
		time::{advance, pause, timeout},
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
		let receipts = Receipts::new();
		let (ended, fenced) = watch::channel(());
		let answers = Answers::new(Some(receipts.clone()), fenced);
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
		receipts.written(4, true);
		assert!(events.recv().now_or_never().is_none());
		receipts.written(5, true);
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
		receipts.written(5, true);
		assert!(events.recv().now_or_never().is_none());
		receipts.written(6, false);
		unconfirmed(&mut events, "6").await;
		assert_eq!(reported.await.unwrap(), AnswerDelivery::Unconfirmed);

		let (lines, signals) = send(7);
		let (settle, reported) = oneshot::channel();
		answers
			.send(&publisher, &input, lines, signals, Some(settle), Some(7))
			.await;
		assert_eq!(delivered.next_line().await.unwrap().as_deref(), Some("answer 7"));
		pause();
		let mut retiring = publisher.retirement();
		advance(WRITE_TIMEOUT).await;
		receipts.written(7, true);
		retiring.wait_for(|retiring| *retiring).await.unwrap();
		assert!(events.recv().now_or_never().is_none());
		drop(ended);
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

	/// An answer that settles its request and writes nothing, as one that
	/// moves a form to its next question does, is taken once the turn records
	/// its signals, with no write to wait for.
	#[tokio::test]
	async fn an_answer_that_writes_nothing_is_taken_once_recorded() {
		let mut child = Command::new("cat")
			.stdin(Stdio::piped())
			.kill_on_drop(true)
			.spawn()
			.unwrap();
		let input = writer(child.stdin.take().unwrap());
		let (publisher, mut events) = Publisher::channel();
		let (_ended, fenced) = watch::channel(());
		let answers = Answers::new(Some(Receipts::new()), fenced);
		let signals = vec![
			Signal::Step(Step::of(Act::Settled {
				key: "0".into(),
				answer: None,
			})),
			Signal::Step(Step::of(Act::Settled {
				key: "1".into(),
				answer: None,
			})),
		];
		let (settle, reported) = oneshot::channel();
		answers
			.send(&publisher, &input, Vec::new(), signals, Some(settle), Some(0))
			.await;
		let Some(Event::Signals(recorded, Some((receipt, delivery)))) = events.recv().now_or_never().flatten() else {
			panic!("the answer was not recorded at once");
		};
		assert_eq!(recorded.len(), 2);
		receipt.send(delivery).unwrap();
		assert_eq!(reported.await.unwrap(), AnswerDelivery::Sent);
		child.kill().await.unwrap();
	}

	#[tokio::test]
	async fn a_provider_receipt_settles_while_transcript_output_is_full() {
		use super::super::events::ANSWER_BACKLOG;
		use crate::bot::runner::receipts::read_tail;
		use std::time::Duration;

		let mut child = Command::new("cat")
			.stdin(Stdio::piped())
			.stdout(Stdio::piped())
			.kill_on_drop(true)
			.spawn()
			.unwrap();
		let input = writer(child.stdin.take().unwrap());
		let mut delivered = BufReader::new(child.stdout.take().unwrap()).lines();
		let (publisher, mut events) = Publisher::channel();
		let receipts = Receipts::new();
		let (_ended, fenced) = watch::channel(());
		let answers = Answers::new(Some(receipts.clone()), fenced);
		let (mut stderr, reader) = tokio::io::duplex(128);
		let tail = tokio::spawn(async move { read_tail(reader, Some(&receipts), 4096).await });
		let (settle, reported) = oneshot::channel();
		answers
			.send(
				&publisher,
				&input,
				vec!["answer\n".into()],
				Vec::new(),
				Some(settle),
				Some(27),
			)
			.await;
		assert_eq!(delivered.next_line().await.unwrap().as_deref(), Some("answer"));
		for _ in 0..ANSWER_BACKLOG {
			publisher.tell(Event::Uncancellable).await;
		}
		let mut later = std::pin::pin!(publisher.tell(Event::Settled { ready: true, taken: 0 }));
		assert!(later.as_mut().now_or_never().is_none());
		assert!(events.recv().now_or_never().is_none());

		// A provider's stderr can contain these bytes too, escaped by the adapter.
		let diagnostic = b"\x1eGlowcap answer 000000000000001b 0\n";
		stderr.write_all(b"\x1e").await.unwrap();
		stderr.write_all(diagnostic).await.unwrap();
		stderr
			.write_all(b"\x1eGlowcap answer 000000000000001b 1\n")
			.await
			.unwrap();
		let Some(Event::Signals(_, Some((receipt, delivery)))) =
			timeout(Duration::from_secs(2), events.recv()).await.unwrap()
		else {
			panic!("the full transcript blocked answer delivery");
		};
		receipt.send(delivery).unwrap();
		assert_eq!(reported.await.unwrap(), AnswerDelivery::Sent);
		for _ in 0..ANSWER_BACKLOG {
			assert!(matches!(events.recv().await, Some(Event::Uncancellable)));
		}
		later.await;
		assert!(matches!(events.recv().await, Some(Event::Settled { .. })));
		drop(stderr);
		assert_eq!(tail.await.unwrap().as_bytes(), diagnostic);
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
