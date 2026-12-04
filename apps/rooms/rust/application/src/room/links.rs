//! The links a line carries. A link is a kind word and the sturdyref of an
//! object the line is about, hosted wherever its owner hosts it.
//!
//! The room keeps a line's links with the line and repeats them to every
//! reader. It never calls one and never learns what a kind means, so what
//! holding a link grants is its host's decision, and whoever posts a link
//! shares it with everyone who can read the room. A reader with no code for
//! a kind shows the line without it.
//!
//! A link is held to the shape and the bound a subject's link is. The links
//! of one line travel as one bounded value after the line's other parts,
//! under `WIRE_TAG`.
use super::subject::{LINK_SCHEME, MAX_LINK, link_shaped};
use crate::word::{MAX_WORD_BYTES, Word};
use alloc::{boxed::Box, string::String, vec::Vec};
use core::cell::Cell;
use serde::{
	Deserialize, Deserializer, Serialize,
	de::{DeserializeSeed, Error as _},
};

/// The most links one line carries. A line is about a few things at most,
/// and each link is one more object every reader's session may follow.
pub const MAX_LINE_LINKS: usize = 4;
/// The tag before a line's links on the wire.
pub const WIRE_TAG: &str = "line-links-v1";
/// The tag and its value.
pub const WIRE_FIELDS: usize = 2;
/// The longest value a poster writes: every link at its bound, each with its
/// kind, its quotes, and its separators. A reader parses nothing longer.
pub const MAX_ENCODED_BYTES: usize = 2 + MAX_LINE_LINKS * (MAX_ENCODED_LINK + MAX_WORD_BYTES + 8);
/// A link at its bound whose every character after the scheme is one JSON
/// writes as two.
const MAX_ENCODED_LINK: usize = 2 * MAX_LINK - LINK_SCHEME.len();

/// Why a line's links were refused. Nothing is dropped or repaired: the
/// links are taken exactly or refused.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Invalid {
	Count,
	/// A poster sent a links value that names none. A line without links sends no value.
	Empty,
	Kind,
	LinkShape,
	/// One line names the same object twice.
	Repeated,
	/// The encoded value is not a list of kind and link pairs.
	Shape,
}
impl core::fmt::Display for Invalid {
	fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
		match self {
			Self::Count => write!(f, "a line carries at most {MAX_LINE_LINKS} links"),
			Self::Empty => f.write_str("a line without links sends no links value"),
			Self::Kind => f.write_str("a line link's kind must be a word"),
			Self::LinkShape => write!(
				f,
				"a line link must be an ocapn:// sturdyref of at most {MAX_LINK} printable ASCII characters"
			),
			Self::Repeated => f.write_str("a line names each linked object once"),
			Self::Shape => f.write_str("a line's links are not a list of kinds and links"),
		}
	}
}
impl core::error::Error for Invalid {}
impl From<Invalid> for String {
	fn from(invalid: Invalid) -> Self {
		alloc::format!("{invalid}")
	}
}

/// One link: the word for the kind of object and where it is.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LineLink {
	kind: Word,
	link: String,
}
impl LineLink {
	pub fn new(kind: &str, link: &str) -> Result<Self, Invalid> {
		let kind = Word::new(kind).ok_or(Invalid::Kind)?;
		if !link_shaped(link) {
			return Err(Invalid::LinkShape);
		}
		Ok(Self {
			kind,
			link: link.into(),
		})
	}
	pub fn kind(&self) -> &Word {
		&self.kind
	}
	pub fn link(&self) -> &str {
		&self.link
	}
}

/// The links of one line, in the order their poster gave them. Valid by
/// construction, and never changed after it, so a line with none holds no
/// allocation.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct LineLinks(Box<[LineLink]>);

impl LineLinks {
	pub fn new(links: impl IntoIterator<Item = LineLink>) -> Result<Self, Invalid> {
		let mut kept: Vec<LineLink> = Vec::new();
		for link in links {
			if kept.len() == MAX_LINE_LINKS {
				return Err(Invalid::Count);
			}
			if kept.iter().any(|held| held.link == link.link) {
				return Err(Invalid::Repeated);
			}
			kept.push(link);
		}
		Ok(Self(kept.into_boxed_slice()))
	}
	pub fn is_empty(&self) -> bool {
		self.0.is_empty()
	}
	pub fn links(&self) -> &[LineLink] {
		&self.0
	}

	/// One transcript link, for the tests that carry some.
	#[cfg(test)]
	pub(crate) fn fixture() -> Self {
		Self([LineLink::new("transcript", "ocapn://abc.tcp-testing-only/s/one").unwrap()].into())
	}

	/// The value a line carries after `WIRE_TAG`: a JSON list of kind and
	/// link pairs, written the way a kept line writes them.
	#[must_use]
	pub fn encode(&self) -> String {
		#[expect(
			clippy::expect_used,
			reason = "a list of string pairs has no failing serialization arm"
		)]
		serde_json::to_string(self).expect("a line's links encode")
	}

	/// Read what `encode` wrote, through the rules it was written under, and
	/// say which rule refused it.
	pub fn decode(encoded: &str) -> Result<Self, Invalid> {
		if encoded.len() > MAX_ENCODED_BYTES {
			return Err(Invalid::Shape);
		}
		let refused = Cell::new(None);
		let mut json = serde_json::Deserializer::from_str(encoded);
		let links = Reader(&refused).deserialize(&mut json);
		links
			.and_then(|links| json.end().map(|()| links))
			.map_err(|_| refused.get().unwrap_or(Invalid::Shape))
	}

	/// The bytes of every kind and link. A room counts them with the text
	/// when it admits the line.
	#[must_use]
	pub fn bytes(&self) -> usize {
		self.0
			.iter()
			.map(|link| link.kind.as_str().len() + link.link.len())
			.sum()
	}

	/// The bytes these links hold, for the budget of whoever keeps the line.
	#[must_use]
	pub fn retained_bytes(&self) -> usize {
		core::mem::size_of_val(&*self.0)
			+ self
				.0
				.iter()
				.map(|link| link.link.capacity() + link.kind.as_str().len())
				.sum::<usize>()
	}
}

/// A kept line writes its links in the form the wire carries.
impl Serialize for LineLinks {
	fn serialize<S: serde::Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
		s.collect_seq(self.0.iter().map(|link| (link.kind.as_str(), link.link.as_str())))
	}
}

/// Reads links through the rules they were written under. A serde error
/// carries only words, so the rule that refused them is left in the cell for
/// a caller that reports it.
struct Reader<'a>(&'a Cell<Option<Invalid>>);
impl<'de> serde::de::Visitor<'de> for Reader<'_> {
	type Value = LineLinks;
	fn expecting(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
		f.write_str("a bounded list of line links")
	}
	fn visit_seq<S: serde::de::SeqAccess<'de>>(self, mut seq: S) -> Result<LineLinks, S::Error> {
		let refuse = |invalid: Invalid| {
			self.0.set(Some(invalid));
			S::Error::custom(invalid)
		};
		let mut links = Vec::new();
		// The count is held before the next link is read.
		while let Some((kind, link)) = seq.next_element::<(String, String)>()? {
			if links.len() == MAX_LINE_LINKS {
				return Err(refuse(Invalid::Count));
			}
			links.push(LineLink::new(&kind, &link).map_err(refuse)?);
		}
		LineLinks::new(links).map_err(refuse)
	}
}
impl<'de> DeserializeSeed<'de> for Reader<'_> {
	type Value = LineLinks;
	fn deserialize<D: Deserializer<'de>>(self, d: D) -> Result<LineLinks, D::Error> {
		d.deserialize_seq(self)
	}
}

/// A kept row reads its links back the way a line's reader does.
impl<'de> Deserialize<'de> for LineLinks {
	fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
		Reader(&Cell::new(None)).deserialize(d)
	}
}

#[cfg(test)]
mod tests {
	use super::*;
	use alloc::format;

	const HERE: &str = "ocapn://abc.tcp-testing-only/s/one";
	const THERE: &str = "ocapn://abc.tcp-testing-only/s/two";

	fn links(pairs: &[(&str, &str)]) -> Result<LineLinks, Invalid> {
		let links: Result<Vec<_>, _> = pairs.iter().map(|(kind, link)| LineLink::new(kind, link)).collect();
		LineLinks::new(links?)
	}

	#[test]
	fn links_are_taken_exactly_or_refused() {
		let two = links(&[("transcript", HERE), ("terminal", THERE)]).unwrap();
		assert_eq!(two.links()[1].kind().as_str(), "terminal");
		assert_eq!(two.links()[1].link(), THERE);
		assert!(links(&[]).unwrap().is_empty());
		assert_eq!(links(&[("Transcript", HERE)]), Err(Invalid::Kind));
		assert_eq!(
			links(&[("transcript", "https://example.com/")]),
			Err(Invalid::LinkShape)
		);
		assert_eq!(links(&[("transcript", "ocapn://a b")]), Err(Invalid::LinkShape));
		assert_eq!(
			links(&[("transcript", HERE), ("terminal", HERE)]),
			Err(Invalid::Repeated)
		);
		let many: Vec<_> = (0..=MAX_LINE_LINKS).map(|at| format!("{HERE}{at}")).collect();
		let many: Vec<_> = many.iter().map(|link| ("transcript", link.as_str())).collect();
		assert_eq!(links(&many), Err(Invalid::Count));
		assert!(links(&many[1..]).is_ok());
	}

	#[test]
	fn links_read_back_as_they_were_written() {
		let two = links(&[("transcript", HERE), ("terminal", THERE)]).unwrap();
		let encoded = two.encode();
		assert_eq!(
			encoded,
			format!("[[\"transcript\",\"{HERE}\"],[\"terminal\",\"{THERE}\"]]")
		);
		assert_eq!(LineLinks::decode(&encoded), Ok(two.clone()));
		// A link may hold a quote or a backslash, and a reader gets the one
		// link its poster wrote, never two.
		let quoted = "ocapn://a\"],[\"terminal\",\"ocapn://b\\";
		let one = links(&[("transcript", quoted)]).unwrap();
		let read = LineLinks::decode(&one.encode()).unwrap();
		assert_eq!((read.links().len(), read.links()[0].link()), (1, quoted));
		assert_eq!(LineLinks::decode("[]"), Ok(LineLinks::default()));
		assert_eq!(LineLinks::default().encode(), "[]");
		// The longest value a poster can write is one a reader accepts: each
		// link at its bound, and each character one JSON writes as two.
		let long = format!("ocapn://{}", "\"".repeat(MAX_LINK - 10));
		let full: Vec<_> = ["\"", "\\"]
			.iter()
			.flat_map(|a| ["\"", "\\"].map(|b| format!("{long}{a}{b}")))
			.collect();
		assert_eq!(full.len(), MAX_LINE_LINKS);
		let full: Vec<_> = full.iter().map(|link| ("abcdefghijklmnop", link.as_str())).collect();
		let full = links(&full).unwrap();
		assert_eq!(
			full.encode().len(),
			MAX_ENCODED_BYTES - 1,
			"all but the comma no last link has"
		);
		assert_eq!(LineLinks::decode(&full.encode()), Ok(full));
	}

	#[test]
	fn a_peer_cannot_send_links_a_poster_could_not_write() {
		for (encoded, why) in [
			("", Invalid::Shape),
			("{}", Invalid::Shape),
			("[{\"kind\":\"transcript\",\"link\":\"ocapn://a/s/b\"}]", Invalid::Shape),
			("[[\"transcript\"]]", Invalid::Shape),
			("[[\"transcript\",\"ocapn://a/s/b\",\"more\"]]", Invalid::Shape),
			("[[\"transcript\",7]]", Invalid::Shape),
			("[[\"transcript\",\"ocapn://a/s/b\"]] more", Invalid::Shape),
			("[[\"Transcript\",\"ocapn://a/s/b\"]]", Invalid::Kind),
			("[[\"transcript\",\"http://a/s/b\"]]", Invalid::LinkShape),
			(
				"[[\"transcript\",\"ocapn://a/s/b\"],[\"terminal\",\"ocapn://a/s/b\"]]",
				Invalid::Repeated,
			),
		] {
			assert_eq!(LineLinks::decode(encoded), Err(why), "{encoded}");
		}
		let many: Vec<_> = (0..=MAX_LINE_LINKS)
			.map(|at| format!("[\"transcript\",\"ocapn://a/s/b{at}\"]"))
			.collect();
		assert_eq!(LineLinks::decode(&format!("[{}]", many.join(","))), Err(Invalid::Count));
		assert!(LineLinks::decode(&format!("[{}]", many[1..].join(","))).is_ok());
		let long = format!("[[\"transcript\",\"ocapn://{}\"]]", "x".repeat(MAX_LINK));
		assert_eq!(LineLinks::decode(&long), Err(Invalid::LinkShape));
		assert_eq!(
			LineLinks::decode(&" ".repeat(MAX_ENCODED_BYTES + 1)),
			Err(Invalid::Shape)
		);
	}
}
