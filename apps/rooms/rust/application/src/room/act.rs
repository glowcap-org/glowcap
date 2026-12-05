//! An act: a signed line in a thread that acts on an agent's live work.
//!
//! An act names the live object it is aimed at, what it does, and the
//! verb's bounded argument. It is a line like any other: the room writes its
//! `from` from the seat that posted it and its `at` from its own clock, and
//! its text is the poster's sentence, which any reader shows as it is. The
//! room checks an act's shape and nothing more. What a verb does belongs to
//! whoever holds the object.
//!
//! `on` is the text of the object's share link, held to the shape and the
//! bound a line's link is, and read by nothing here. The room never logs it.
use super::subject::{MAX_LINK, link_shaped};
use alloc::{boxed::Box, format, string::String, vec::Vec};
use serde::{Deserialize, Serialize};

/// The tag before a line's act on the wire.
pub const WIRE_TAG: &str = "line-act-v1";
/// The arguments a line's act takes on the wire: its tag and its value.
pub const WIRE_FIELDS: usize = 2;
/// The most bytes a verb's argument holds.
pub const MAX_BODY: usize = 1024;
/// The longest value a poster writes: the link and the body at their bounds,
/// each as JSON writes it at worst, with the verb, quotes, and separators.
pub const MAX_ENCODED_BYTES: usize = 2 * MAX_LINK + 2 * MAX_BODY + 32;

/// What an act does.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Verb {
	/// End the turn the object is working on.
	Stop,
	/// Answer a question the object asked. The body names the entry and the
	/// option chosen.
	Answer,
	/// Change one of the object's settings.
	Set,
}
impl Verb {
	pub const ALL: [Self; 3] = [Self::Stop, Self::Answer, Self::Set];
	pub const fn wire(self) -> &'static str {
		match self {
			Self::Stop => "stop",
			Self::Answer => "answer",
			Self::Set => "set",
		}
	}
	pub fn parse(word: &str) -> Option<Self> {
		Self::ALL.into_iter().find(|verb| verb.wire() == word)
	}
}

/// Why an act was refused. Nothing is dropped or repaired: an act is taken
/// exactly or refused.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Invalid {
	/// The object is not named by a share link.
	On,
	/// The verb is not one this room knows.
	Verb,
	/// The argument is past its bound.
	Body,
	/// The encoded value is not a list of a link, a verb, and hex bytes.
	Shape,
}
impl core::fmt::Display for Invalid {
	fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
		match self {
			Self::On => write!(
				f,
				"an act's target must be an ocapn:// share link of at most {MAX_LINK} printable ASCII characters"
			),
			Self::Verb => f.write_str("an act's verb is stop, answer, or set"),
			Self::Body => write!(f, "an act's argument is at most {MAX_BODY} bytes"),
			Self::Shape => f.write_str("an act is not a link, a verb, and an argument"),
		}
	}
}
impl core::error::Error for Invalid {}
impl From<Invalid> for String {
	fn from(invalid: Invalid) -> Self {
		format!("{invalid}")
	}
}

/// One act, valid by construction and never changed after it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Act {
	on: String,
	verb: Verb,
	body: Box<[u8]>,
}

impl Act {
	pub fn new(on: &str, verb: &str, body: &[u8]) -> Result<Self, Invalid> {
		if !link_shaped(on) {
			return Err(Invalid::On);
		}
		let verb = Verb::parse(verb).ok_or(Invalid::Verb)?;
		if body.len() > MAX_BODY {
			return Err(Invalid::Body);
		}
		Ok(Self {
			on: on.into(),
			verb,
			body: body.into(),
		})
	}
	/// The share link of the object this act is aimed at.
	pub fn on(&self) -> &str {
		&self.on
	}
	pub fn verb(&self) -> Verb {
		self.verb
	}
	pub fn body(&self) -> &[u8] {
		&self.body
	}

	/// The value after `WIRE_TAG`: a JSON list of the link, the verb, and the
	/// argument in lowercase hex.
	#[must_use]
	pub fn encode(&self) -> String {
		#[expect(
			clippy::expect_used,
			reason = "a list of three strings has no failing serialization arm"
		)]
		serde_json::to_string(self).expect("an act encodes")
	}
	/// Read what `encode` wrote, through the rules it was written under.
	pub fn decode(encoded: &str) -> Result<Self, Invalid> {
		if encoded.len() > MAX_ENCODED_BYTES {
			return Err(Invalid::Shape);
		}
		let (on, verb, body) = serde_json::from_str::<(String, String, String)>(encoded).map_err(|_| Invalid::Shape)?;
		let body = unhex(&body).ok_or(Invalid::Shape)?;
		Self::new(&on, &verb, &body)
	}
	/// The bytes this act holds, for the budget of whoever keeps the line.
	#[must_use]
	pub fn retained_bytes(&self) -> usize {
		core::mem::size_of::<Self>() + self.on.capacity() + self.body.len()
	}
}

/// A kept line writes its act in the form the wire carries.
impl Serialize for Act {
	fn serialize<S: serde::Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
		(self.on.as_str(), self.verb.wire(), crate::fields::lower_hex(&self.body)).serialize(s)
	}
}
/// A kept row reads its act back the way a line's reader does.
impl<'de> Deserialize<'de> for Act {
	fn deserialize<D: serde::Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
		use serde::de::Error as _;
		let (on, verb, body) = <(String, String, String)>::deserialize(d)?;
		let body = unhex(&body).ok_or_else(|| D::Error::custom(Invalid::Shape))?;
		Self::new(&on, &verb, &body).map_err(D::Error::custom)
	}
}

/// Bytes from lowercase hex, or none for anything else.
pub fn unhex(text: &str) -> Option<Vec<u8>> {
	let digit = |byte: u8| match byte {
		b'0'..=b'9' => Some(byte - b'0'),
		b'a'..=b'f' => Some(byte - b'a' + 10),
		_ => None,
	};
	let bytes = text.as_bytes();
	if !bytes.len().is_multiple_of(2) {
		return None;
	}
	bytes
		.as_chunks::<2>()
		.0
		.iter()
		.map(|[high, low]| Some(digit(*high)? << 4 | digit(*low)?))
		.collect()
}

#[cfg(test)]
mod tests {
	use super::*;
	use alloc::{format, vec};

	const ON: &str = "ocapn://abc.tcp-testing-only/s/one";

	#[test]
	fn an_act_is_taken_exactly_or_refused() {
		let act = Act::new(ON, "answer", b"7:b").unwrap();
		assert_eq!((act.on(), act.verb(), act.body()), (ON, Verb::Answer, &b"7:b"[..]));
		assert!(Act::new(ON, "stop", b"").is_ok());
		assert_eq!(Act::new("https://example.com/", "stop", b""), Err(Invalid::On));
		assert_eq!(Act::new("ocapn://a b", "stop", b""), Err(Invalid::On));
		assert_eq!(
			Act::new(&format!("ocapn://{}", "x".repeat(MAX_LINK)), "stop", b""),
			Err(Invalid::On)
		);
		assert_eq!(Act::new(ON, "Stop", b""), Err(Invalid::Verb));
		assert_eq!(Act::new(ON, "kill", b""), Err(Invalid::Verb));
		assert!(Act::new(ON, "set", &vec![0; MAX_BODY]).is_ok());
		assert_eq!(Act::new(ON, "set", &vec![0; MAX_BODY + 1]), Err(Invalid::Body));
	}

	#[test]
	fn an_act_reads_back_as_it_was_written() {
		let act = Act::new(ON, "set", &[0, 255, 16]).unwrap();
		assert_eq!(act.encode(), format!(r#"["{ON}","set","00ff10"]"#));
		assert_eq!(Act::decode(&act.encode()), Ok(act));
		// The longest value a poster can write is one a reader accepts.
		let on = format!("ocapn://{}", "\"".repeat(MAX_LINK - 8));
		let full = Act::new(&on, "answer", &[255; MAX_BODY]).unwrap();
		assert!(full.encode().len() <= MAX_ENCODED_BYTES);
		assert_eq!(Act::decode(&full.encode()), Ok(full));
		for (encoded, why) in [
			("", Invalid::Shape),
			("{}", Invalid::Shape),
			(r#"["ocapn://a/s/b","stop"]"#, Invalid::Shape),
			(r#"["ocapn://a/s/b","stop","0"]"#, Invalid::Shape),
			(r#"["ocapn://a/s/b","stop","0G"]"#, Invalid::Shape),
			(r#"["ocapn://a/s/b","stop","0A"]"#, Invalid::Shape),
			(r#"["ocapn://a/s/b","stop",""] more"#, Invalid::Shape),
			(r#"["http://a/s/b","stop",""]"#, Invalid::On),
			(r#"["ocapn://a/s/b","kill",""]"#, Invalid::Verb),
		] {
			assert_eq!(Act::decode(encoded), Err(why), "{encoded}");
		}
		let body = "00".repeat(MAX_BODY + 1);
		assert_eq!(Act::decode(&format!(r#"["{ON}","stop","{body}"]"#)), Err(Invalid::Body));
		assert_eq!(Act::decode(&" ".repeat(MAX_ENCODED_BYTES + 1)), Err(Invalid::Shape));
	}
}
