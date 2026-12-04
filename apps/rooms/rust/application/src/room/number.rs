//! A direct line's number: the id its author's own workspace gave it.
//!
//! A direct conversation has two sides and no room to number its lines, so
//! the author states the number it keeps the line under. The line's shared
//! identity is that number and the author, who is the peer it arrived from.
//! A line that states none is still a line, and has no shared identity.
use super::message::LineId;
use alloc::string::{String, ToString};

/// The tag before a direct line's number on the wire.
pub const WIRE_TAG: &str = "line-number-v1";
/// The arguments a line's number takes on the wire: its tag and its value.
pub const WIRE_FIELDS: usize = 2;

/// The value after `WIRE_TAG`: the number in decimal.
#[must_use]
pub fn encode(number: LineId) -> String {
	number.get().to_string()
}

/// Read what `encode` wrote. Only that form reads, so a number has one
/// spelling.
#[must_use]
pub fn decode(value: &str) -> Option<LineId> {
	let number = LineId::new(value.parse().ok()?)?;
	(encode(number) == value).then_some(number)
}

#[cfg(test)]
mod tests {
	use super::*;

	#[test]
	fn a_number_has_one_spelling() {
		let number = LineId::new(42).unwrap();
		assert_eq!(encode(number), "42");
		assert_eq!(decode("42"), Some(number));
		for refused in [
			"",
			"0",
			"042",
			"+42",
			"-1",
			"4 2",
			"4.0",
			"9007199254740992",
			"18446744073709551616",
		] {
			assert_eq!(decode(refused), None, "{refused:?}");
		}
		assert_eq!(decode("9007199254740991"), LineId::new((1 << 53) - 1));
	}
}
