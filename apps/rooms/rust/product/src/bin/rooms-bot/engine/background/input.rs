//! What readers type into one command. Each call's bytes wait in the
//! command's queue of [`MAX_TYPED`] calls until its terminal takes them, and
//! a call past that is refused. A command that reads nothing therefore holds
//! at most [`MAX_TYPED`] calls and the one its terminal is taking, each at
//! most [`MAX_CALL_BYTES`](rooms_application::live::hosting::MAX_CALL_BYTES).
use crate::bot::background::process::Input;
use std::{future::pending, io};
use tokio::sync::mpsc::{self, error::TrySendError};

/// The most calls of typing a command holds before its terminal takes them.
const MAX_TYPED: usize = 8;
/// Refuses typing while the command's queue is full.
pub const UNTAKEN: &str = "The command has not read what was typed earlier, so these keys were not sent.";
/// Refuses typing once the command has ended or its terminal takes no more.
pub const UNREAD: &str = "The command no longer reads what is typed, so these keys were not sent.";

/// Where readers' calls put what they type, held in the command table.
pub struct Keys(mpsc::Sender<Vec<u8>>);

/// The command's end of its queue, from before its terminal opens.
pub struct Queue(mpsc::Receiver<Vec<u8>>);

/// A command's queue, empty.
pub fn queue() -> (Keys, Queue) {
	let (keys, queue) = mpsc::channel(MAX_TYPED);
	(Keys(keys), Queue(queue))
}

impl Keys {
	/// Queue `bytes` for the terminal, or say why they were refused.
	pub fn send(&self, bytes: &[u8]) -> Result<(), &'static str> {
		self.0.try_send(bytes.to_vec()).map_err(|refused| match refused {
			TrySendError::Full(_) => UNTAKEN,
			TrySendError::Closed(_) => UNREAD,
		})
	}
}

impl Queue {
	/// Type what waits here into `input`, once the command's terminal opens.
	pub fn open(self, input: Input) -> Typed {
		Typed {
			queue: self.0,
			taking: Vec::new(),
			input,
		}
	}
}

/// The command's end once its terminal is open: the calls not yet taken
/// and the bytes of the one its terminal is taking.
pub struct Typed {
	queue: mpsc::Receiver<Vec<u8>>,
	taking: Vec<u8>,
	input: Input,
}

impl Typed {
	/// Take the next call, or write what the terminal takes of the one
	/// taken. A select may drop it at any wait, since it keeps every byte it
	/// has not written, and once it is closed it waits forever. A failed
	/// write closes it, because the terminal takes no more.
	pub async fn step(&mut self) -> io::Result<()> {
		if self.taking.is_empty() {
			match self.queue.recv().await {
				Some(bytes) => self.taking = bytes,
				None => pending().await,
			}
			return Ok(());
		}
		let written = match self.input.write(&self.taking).await {
			Ok(0) => Err(io::ErrorKind::WriteZero.into()),
			written => written,
		};
		match written {
			Ok(count) => {
				self.taking.drain(..count);
				Ok(())
			}
			Err(error) => {
				self.close();
				Err(error)
			}
		}
	}

	/// Take nothing more: drop what waits, and refuse every call after.
	pub fn close(&mut self) {
		self.queue.close();
		while self.queue.try_recv().is_ok() {}
		self.taking.clear();
	}
}

#[cfg(test)]
mod tests;
