//! Canonical RFC 4648 base64: the padded standard alphabet, written one way
//! and read back only in that form.
use alloc::{string::String, vec::Vec};

const ALPHABET: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

pub fn encode(bytes: &[u8]) -> String {
	let mut out = String::with_capacity(bytes.len().div_ceil(3) * 4);
	for chunk in bytes.chunks(3) {
		let word = (u32::from(chunk[0]) << 16)
			| (chunk.get(1).map_or(0, |b| u32::from(*b)) << 8)
			| chunk.get(2).map_or(0, |b| u32::from(*b));
		let symbols = [(word >> 18) & 63, (word >> 12) & 63, (word >> 6) & 63, word & 63];
		for (at, symbol) in symbols.into_iter().enumerate() {
			if at <= chunk.len() {
				out.push(ALPHABET[symbol as usize] as char);
			} else {
				out.push('=');
			}
		}
	}
	out
}

fn value(byte: u8) -> Option<u8> {
	Some(match byte {
		b'A'..=b'Z' => byte - b'A',
		b'a'..=b'z' => byte - b'a' + 26,
		b'0'..=b'9' => byte - b'0' + 52,
		b'+' => 62,
		b'/' => 63,
		_ => return None,
	})
}

/// The decoded length of canonical base64, or `None` for text that is not
/// that: wrong length, a stray character, or padding that leaves set bits
/// beyond the decoded bytes.
pub fn decoded_length(text: &str) -> Option<usize> {
	let bytes = text.as_bytes();
	if bytes.is_empty() {
		return Some(0);
	}
	if !bytes.len().is_multiple_of(4) {
		return None;
	}
	let padding = bytes.iter().rev().take(2).take_while(|byte| **byte == b'=').count();
	let data = bytes.len() - padding;
	if bytes[..data].iter().any(|byte| value(*byte).is_none()) {
		return None;
	}
	let last = value(bytes[data - 1])?;
	if padding == 2 && last & 0x0f != 0 {
		return None;
	}
	if padding == 1 && last & 0x03 != 0 {
		return None;
	}
	Some(bytes.len() / 4 * 3 - padding)
}

/// The bytes canonical base64 holds, or `None` for text that is not that.
pub fn decode(text: &str) -> Option<Vec<u8>> {
	let length = decoded_length(text)?;
	let mut out = Vec::with_capacity(length.next_multiple_of(3));
	for quad in text.as_bytes().chunks(4) {
		// Padding counts as zero bits, which the length then leaves out.
		let word = quad
			.iter()
			.fold(0u32, |word, byte| (word << 6) | u32::from(value(*byte).unwrap_or(0)));
		out.extend_from_slice(&word.to_be_bytes()[1..]);
	}
	out.truncate(length);
	Some(out)
}

/// Bytes as one base64 text in a serialized value, for `serde(with)`.
pub mod as_text {
	use alloc::vec::Vec;
	use serde::{Deserializer, Serializer, de};

	pub fn serialize<S: Serializer>(bytes: &[u8], serializer: S) -> Result<S::Ok, S::Error> {
		serializer.serialize_str(&super::encode(bytes))
	}

	struct Bytes;
	impl de::Visitor<'_> for Bytes {
		type Value = Vec<u8>;
		fn expecting(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
			f.write_str("canonical base64")
		}
		fn visit_str<E: de::Error>(self, text: &str) -> Result<Vec<u8>, E> {
			super::decode(text).ok_or_else(|| E::invalid_value(de::Unexpected::Str(text), &self))
		}
	}

	pub fn deserialize<'de, D: Deserializer<'de>>(deserializer: D) -> Result<Vec<u8>, D::Error> {
		deserializer.deserialize_str(Bytes)
	}
}

#[cfg(test)]
mod tests {
	use super::{decode, decoded_length, encode};
	use alloc::vec::Vec;

	#[test]
	fn bytes_of_every_length_read_back_as_themselves() {
		let bytes: Vec<u8> = (0..=255).collect();
		for length in [0, 1, 2, 3, 4, 5, 255, 256] {
			let text = encode(&bytes[..length]);
			assert_eq!(decoded_length(&text), Some(length));
			assert_eq!(decode(&text).as_deref(), Some(&bytes[..length]));
		}
		assert_eq!(encode(b"abc"), "YWJj");
		assert_eq!(encode(b"a"), "YQ==");
	}

	#[test]
	fn text_that_is_not_canonical_is_refused() {
		// A stray character, a wrong length, padding in the middle, and
		// padding that leaves set bits.
		for text in ["YW-j", "YWJ", "YQ=a", "=QQQ", "YR==", "YWK="] {
			assert_eq!(decode(text), None, "{text}");
		}
	}
}
