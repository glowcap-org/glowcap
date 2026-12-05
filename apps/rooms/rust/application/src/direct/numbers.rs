//! The numbers one peer's direct lines arrived under. A line's shared
//! identity is its author's number, and the author sends each number once: a
//! direct send is one capability call that the sender never repeats under the
//! same number, so a second line with a number already heard is a peer
//! repeating itself and is refused. The memory is the last `MEMORY` numbers, so
//! it costs the same however long the conversation runs, and a repeat older
//! than that is taken as the new line it claims to be.
use super::Error;
use crate::room::message::LineId;
use alloc::collections::VecDeque;

/// How many of a peer's last numbers a receiver holds.
pub const MEMORY: usize = 256;

#[derive(Debug, Default)]
pub struct Heard(VecDeque<LineId>);

impl Heard {
	/// Refuse `number` when it repeats one heard, changing nothing. A line
	/// that states no number is never a repeat.
	pub fn check(&self, number: Option<LineId>) -> Result<(), Error> {
		match number {
			Some(number) if self.0.contains(&number) => Err(Error::Repeated),
			_ => Ok(()),
		}
	}
	/// Remember `number` once its line is delivered, so a line refused for
	/// any other reason can be sent again under it.
	pub fn keep(&mut self, number: Option<LineId>) {
		let Some(number) = number else {
			return;
		};
		if self.0.len() == MEMORY {
			self.0.pop_front();
		}
		self.0.push_back(number);
	}
}

#[cfg(test)]
mod tests {
	use super::*;

	fn number(value: u64) -> Option<LineId> {
		LineId::new(value)
	}

	#[test]
	fn a_number_is_heard_once() {
		let mut heard = Heard::default();
		assert_eq!(heard.check(number(5)), Ok(()));
		// A number checked and not kept, because its line was refused, is not heard.
		assert_eq!(heard.check(number(5)), Ok(()));
		heard.keep(number(5));
		heard.keep(number(6));
		assert_eq!(heard.check(number(5)), Err(Error::Repeated));
		assert_eq!(heard.check(number(6)), Err(Error::Repeated));
		assert_eq!(heard.check(number(7)), Ok(()));
	}

	#[test]
	fn a_line_without_a_number_is_never_a_repeat() {
		let mut heard = Heard::default();
		for _ in 0..3 {
			assert_eq!(heard.check(None), Ok(()));
			heard.keep(None);
		}
		assert_eq!(heard.0.len(), 0);
	}

	#[test]
	fn the_memory_is_bounded_and_forgets_the_oldest() {
		let mut heard = Heard::default();
		for value in 1..=MEMORY as u64 {
			heard.keep(number(value));
		}
		assert_eq!(heard.check(number(1)), Err(Error::Repeated));
		heard.keep(number(MEMORY as u64 + 1));
		assert_eq!(heard.check(number(1)), Ok(()), "the oldest number was forgotten");
		assert_eq!(heard.0.len(), MEMORY);
	}
}
