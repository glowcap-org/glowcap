//! What a connected IRC client sends, one message at a time, and the probe
//! that finds a client gone without closing its connection.
use rooms_application::server::irc::protocol::{LineReader, Message, read_line};
use std::{collections::VecDeque, future::Future, time::Duration};
use tokio::io::{AsyncRead, AsyncReadExt};

/// How long a registered client may say nothing before the server asks
/// whether it is there.
pub(super) const IDLE: Duration = Duration::from_secs(120);
/// How long a client asked whether it is there has to say anything.
pub(super) const ANSWER: Duration = Duration::from_secs(60);

pub(super) struct Input<R> {
	reader: R,
	framing: LineReader,
	pending: VecDeque<Message>,
}
impl<R: AsyncRead + Unpin> Input<R> {
	pub(super) fn new(reader: R) -> Self {
		Self {
			reader,
			framing: LineReader::default(),
			pending: VecDeque::new(),
		}
	}
	pub(super) async fn next(&mut self) -> Result<Option<Message>, String> {
		loop {
			if let Some(message) = self.pending.pop_front() {
				return Ok(Some(message));
			}
			let mut bytes = [0u8; 4096];
			let size = self.reader.read(&mut bytes).await.map_err(|e| e.to_string())?;
			if size == 0 {
				self.framing.end().map_err(|e| e.to_string())?;
				return Ok(None);
			}
			for line in self.framing.feed(&bytes[..size]).map_err(|e| e.to_string())? {
				self.pending.push_back(read_line(&line).map_err(|e| e.to_string())?);
			}
		}
	}
	/// The next message from a client that may have gone without closing.
	/// One silent for [`IDLE`] is sent `ping`, and one that then says nothing
	/// for [`ANSWER`] is refused, which ends its connection and frees its
	/// place. Only a whole message counts as an answer, so bytes that never
	/// finish a line keep no place.
	pub(super) async fn next_live<P>(&mut self, ping: impl FnOnce() -> P) -> Result<Option<Message>, String>
	where
		P: Future<Output = Result<(), String>>,
	{
		// A read that is dropped at its deadline has taken no bytes.
		if let Ok(next) = tokio::time::timeout(IDLE, self.next()).await {
			return next;
		}
		// The question shares the answer's deadline, because a write to a
		// client that is gone can wait on a full socket for as long.
		let answered = async {
			ping().await?;
			self.next().await
		};
		tokio::time::timeout(ANSWER, answered)
			.await
			.map_err(|_| "IRC client stopped answering".to_owned())?
	}
}

#[cfg(test)]
mod tests {
	use super::*;
	use std::cell::Cell;
	use tokio::io::AsyncWriteExt;

	#[tokio::test(start_paused = true)]
	async fn a_silent_client_is_asked_once_and_refused_when_it_stays_silent() {
		let (mut client, server) = tokio::io::duplex(64);
		let mut input = Input::new(server);
		let asked = Cell::new(0);
		let ping = || async {
			asked.set(asked.get() + 1);
			Ok(())
		};

		// A client that speaks within the idle time is never asked.
		client.write_all(b"NICK ada\r\n").await.unwrap();
		assert_eq!(input.next_live(ping).await.unwrap().unwrap().command, "NICK");
		assert_eq!(asked.get(), 0);

		// One that answers the question stays.
		let started = tokio::time::Instant::now();
		let answering = async {
			tokio::time::sleep(IDLE + ANSWER / 2).await;
			client.write_all(b"PONG :rooms\r\n").await.unwrap();
		};
		let (answer, ()) = tokio::join!(input.next_live(ping), answering);
		assert_eq!(answer.unwrap().unwrap().command, "PONG");
		assert_eq!(asked.get(), 1);
		assert_eq!(started.elapsed(), IDLE + ANSWER / 2);

		// One that stays silent is gone after the answer time.
		let started = tokio::time::Instant::now();
		assert_eq!(input.next_live(ping).await.unwrap_err(), "IRC client stopped answering");
		assert_eq!(asked.get(), 2);
		assert_eq!(started.elapsed(), IDLE + ANSWER);

		// So is one whose socket never takes the question.
		let started = tokio::time::Instant::now();
		let stuck = || std::future::pending();
		assert_eq!(
			input.next_live(stuck).await.unwrap_err(),
			"IRC client stopped answering"
		);
		assert_eq!(started.elapsed(), IDLE + ANSWER);
	}
}
