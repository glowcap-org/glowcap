//! Where a line the bot sends belongs, in the form the bot keeps it: the main
//! stream, or a thread by its word. The bot stores it with a send in its
//! ledger and its receipts, so it reads and writes as the text a line's place
//! part carries.
use rooms_application::room::place::Place;
use serde::{Deserialize, Deserializer, Serialize, Serializer};

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Spot(pub Place);

impl Spot {
	pub fn is_main(&self) -> bool {
		self.0 == Place::Main
	}
}

impl Serialize for Spot {
	fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
		serializer.serialize_str(&self.0.encode().unwrap_or_default())
	}
}

impl<'de> Deserialize<'de> for Spot {
	fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
		let text = String::deserialize(deserializer)?;
		if text.is_empty() {
			return Ok(Self::default());
		}
		Place::decode(&text).map(Self).map_err(serde::de::Error::custom)
	}
}

#[cfg(test)]
mod tests {
	use super::*;
	use rooms_application::room::place::ThreadWord;

	#[test]
	fn a_spot_is_the_text_its_place_part_carries_and_empty_for_the_main_stream() {
		let word = ThreadWord::from_bits(7);
		for place in [Place::Main, Place::Opens(word), Place::In(word)] {
			let json = serde_json::to_string(&Spot(place)).unwrap();
			assert_eq!(serde_json::from_str::<Spot>(&json).unwrap(), Spot(place));
		}
		assert!(serde_json::from_str::<Spot>("\"in:x\"").is_err());
	}
}
