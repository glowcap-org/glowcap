//! How a recorded line files: where it belongs, what it does, and the number
//! its author keeps it under. A row writes these only for a line that has
//! some, after its links, as one JSON object of the keys it has. A replay
//! files each line at its place, so a thread's lines stay out of the main
//! chat after it as they do in it.
use super::Error;
use crate::room::{
	act::{self, Act},
	message::LineId,
	place::Place,
};
use alloc::{boxed::Box, string::String};
use serde::{Deserialize, Serialize};

/// The longest value a row writes: the act at its bound, the place's word,
/// the number, and the keys.
pub const MAX_ENCODED_BYTES: usize = act::MAX_ENCODED_BYTES + 128;

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Filing {
	/// The main stream, a room thread, or the direct session composer.
	pub place: Place,
	/// What the line does to a live object.
	pub act: Option<Box<Act>>,
	/// A direct line's number in its author's workspace.
	pub number: Option<LineId>,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Wire {
	#[serde(default, skip_serializing_if = "Option::is_none")]
	place: Option<String>,
	#[serde(default, skip_serializing_if = "Option::is_none")]
	act: Option<Act>,
	#[serde(default, skip_serializing_if = "Option::is_none")]
	number: Option<u64>,
}

/// What a line that files in the main stream and says nothing more holds.
static NONE: Filing = Filing {
	place: Place::Main,
	act: None,
	number: None,
};

impl Filing {
	/// The filing a record holds, which is none for most lines. A record keeps
	/// its filing behind one pointer, so a line that has none costs no more
	/// than that.
	#[must_use]
	pub fn of(kept: &Option<Box<Self>>) -> &Self {
		kept.as_deref().unwrap_or(&NONE)
	}
	/// The form a record keeps: nothing for an empty filing.
	#[must_use]
	pub fn kept(self) -> Option<Box<Self>> {
		if self.is_empty() { None } else { Some(Box::new(self)) }
	}
	/// Whether the line files in the main stream and says nothing more, which
	/// a row writes as no value at all.
	pub fn is_empty(&self) -> bool {
		self.place == Place::Main && self.act.is_none() && self.number.is_none()
	}
	/// The parts as a record holds them: the place's text, the act, and the
	/// number as an integer.
	pub fn parts(&self) -> (Option<String>, Option<&Act>, Option<u64>) {
		(self.place.encode(), self.act.as_deref(), self.number.map(LineId::get))
	}
	/// Read the parts a document or a row names. A place that is not one, a
	/// number that is not an id, and an empty filing all refuse, because
	/// a record writes none of them.
	pub fn read(place: Option<&str>, act: Option<Act>, number: Option<u64>) -> Result<Self, Error> {
		let place = match place {
			Some(place) => Place::decode(place).map_err(|_| Error::Record)?,
			None => Place::Main,
		};
		let number = number
			.map(|number| LineId::new(number).ok_or(Error::Record))
			.transpose()?;
		Ok(Self {
			place,
			act: act.map(Box::new),
			number,
		})
	}
	/// The row's value, written only when `is_empty` is false.
	pub fn encode(&self) -> String {
		let (place, act, number) = self.parts();
		let wire = Wire {
			place,
			act: act.cloned(),
			number,
		};
		#[expect(
			clippy::expect_used,
			reason = "an object of text and integers has no failing serialization arm"
		)]
		serde_json::to_string(&wire).expect("a filing encodes")
	}
	/// Read what `encode` wrote, and refuse an empty object.
	pub fn decode(encoded: &str) -> Result<Self, Error> {
		if encoded.len() > MAX_ENCODED_BYTES {
			return Err(Error::Record);
		}
		let Wire { place, act, number } = serde_json::from_str(encoded).map_err(|_| Error::Record)?;
		let filing = Self::read(place.as_deref(), act, number)?;
		if filing.is_empty() {
			Err(Error::Record)
		} else {
			Ok(filing)
		}
	}
	/// The bytes this filing holds, for the budget of whoever keeps the row.
	pub fn retained_bytes(&self) -> usize {
		core::mem::size_of::<Self>() + self.act.as_deref().map_or(0, Act::retained_bytes)
	}
	/// What a recorded line keeps of `self` once it is `withdrawn`: its place
	/// and number, which say where and what it is, and no act.
	#[must_use]
	pub fn after(&self, withdrawn: bool) -> Self {
		Self {
			place: self.place,
			act: self.act.clone().filter(|_| !withdrawn),
			number: self.number,
		}
	}
}

#[cfg(test)]
mod tests {
	use super::*;
	use crate::room::place::ThreadWord;

	fn full() -> Filing {
		Filing {
			place: Place::In(ThreadWord::from_bits(0xfeed)),
			act: Some(Box::new(
				Act::new(concat!("oca", "pn://abc.tcp-testing-only/s/one"), "set", &[1, 2]).unwrap(),
			)),
			number: LineId::new(7),
		}
	}

	#[test]
	fn a_filing_reads_back_as_it_was_written() {
		let filing = full();
		assert_eq!(Filing::decode(&filing.encode()), Ok(filing));
		let numbered = Filing {
			number: LineId::new(3),
			..Filing::default()
		};
		assert_eq!(numbered.encode(), r#"{"number":3}"#);
		assert_eq!(Filing::decode(&numbered.encode()), Ok(numbered));
	}

	#[test]
	fn a_filing_refuses_what_a_row_does_not_write() {
		for encoded in [
			"{}",
			"[]",
			r#"{"place":"in:short"}"#,
			r#"{"number":0}"#,
			r#"{"number":-1}"#,
			r#"{"act":["http://a/s/b","stop",""]}"#,
			r#"{"number":1,"extra":1}"#,
		] {
			assert_eq!(Filing::decode(encoded), Err(Error::Record), "{encoded}");
		}
		assert!(Filing::default().is_empty());
	}

	#[test]
	fn a_withdrawn_line_keeps_its_place_and_number_and_no_act() {
		let kept = full().after(true);
		assert_eq!((kept.place, kept.number, kept.act), (full().place, full().number, None));
		assert_eq!(full().after(false), full());
	}
}
