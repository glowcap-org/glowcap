//! What a reader keeps of a harness line too long to read: the scalar
//! members of its top-level object, as raw JSON text, wherever in the line
//! they stand.

/// The longest member name or value kept.
const MAX_MEMBER_BYTES: usize = 256;
/// The most members kept.
const MAX_MEMBERS: usize = 16;

/// The scalar members of a line too long to read whole.
#[derive(Debug, Default, PartialEq, Eq)]
pub struct Skipped {
	members: Vec<(String, String)>,
}

impl Skipped {
	/// The raw JSON text of the top-level member `name`. A string keeps its
	/// quotes.
	pub fn member(&self, name: &str) -> Option<&str> {
		self.members
			.iter()
			.find(|(key, _)| key == name)
			.map(|(_, value)| value.as_str())
	}

	/// The top-level member `name` when it is a string.
	pub fn text(&self, name: &str) -> Option<String> {
		serde_json::from_str(self.member(name)?).ok()
	}
}

/// Where the scanner stands in the line.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum State {
	/// Before the object's opening brace.
	Before,
	/// Where a member's name starts, or where the object closes when `empty`.
	Key { empty: bool },
	/// Inside a member's name.
	InKey { escaped: bool },
	/// Between a member's name and its colon.
	Colon,
	/// Where a member's value starts.
	Value,
	/// Inside a string value.
	InString { escaped: bool },
	/// Inside a number, `true`, `false`, or `null`.
	InScalar,
	/// Inside an object or an array value, `depth` levels down.
	Nested {
		depth: usize,
		in_string: bool,
		escaped: bool,
	},
	/// After a member's value.
	After,
	/// After the object's closing brace.
	Closed,
	/// The line is not one JSON object.
	Refused,
}

/// Reads the scalar members of one JSON object's top level as its bytes go
/// by, and holds nothing else of it.
#[derive(Debug)]
pub struct Scanner {
	state: State,
	key: Vec<u8>,
	value: Vec<u8>,
	/// Whether the name or the value being read passed its bound.
	over: bool,
	members: Vec<(String, String)>,
}

impl Default for Scanner {
	fn default() -> Self {
		Self {
			state: State::Before,
			key: Vec::new(),
			value: Vec::new(),
			over: false,
			members: Vec::new(),
		}
	}
}

impl Scanner {
	/// Read the next bytes of the line.
	pub fn feed(&mut self, bytes: &[u8]) {
		for &byte in bytes {
			self.state = self.step(byte);
		}
	}

	/// What the line held, when it was one whole object. A line that was not
	/// holds nothing.
	pub fn finish(self) -> Skipped {
		match self.state {
			State::Closed => Skipped { members: self.members },
			_ => Skipped::default(),
		}
	}

	fn step(&mut self, byte: u8) -> State {
		let space = byte.is_ascii_whitespace();
		match self.state {
			State::Refused => State::Refused,
			State::Before | State::Closed if space => self.state,
			State::Before if byte == b'{' => State::Key { empty: true },
			State::Before | State::Closed => State::Refused,
			State::Key { .. } | State::Colon | State::Value | State::After if space => self.state,
			State::Key { empty: true } if byte == b'}' => State::Closed,
			State::Key { .. } if byte == b'"' => {
				self.key.clear();
				self.over = false;
				State::InKey { escaped: false }
			}
			State::Key { .. } => State::Refused,
			State::InKey { escaped: false } if byte == b'"' => State::Colon,
			State::InKey { escaped } => {
				self.hold(byte, true);
				State::InKey {
					escaped: !escaped && byte == b'\\',
				}
			}
			State::Colon if byte == b':' => State::Value,
			State::Colon => State::Refused,
			State::Value => {
				self.value.clear();
				match byte {
					b'"' => {
						self.hold(byte, false);
						State::InString { escaped: false }
					}
					b'{' | b'[' => State::Nested {
						depth: 1,
						in_string: false,
						escaped: false,
					},
					b'-' | b'0'..=b'9' | b't' | b'f' | b'n' => {
						self.hold(byte, false);
						State::InScalar
					}
					_ => State::Refused,
				}
			}
			State::InString { escaped } => {
				self.hold(byte, false);
				if !escaped && byte == b'"' {
					self.keep();
					State::After
				} else {
					State::InString {
						escaped: !escaped && byte == b'\\',
					}
				}
			}
			State::InScalar if space || byte == b',' || byte == b'}' => {
				self.keep();
				Self::after(byte)
			}
			State::InScalar => {
				self.hold(byte, false);
				State::InScalar
			}
			State::Nested {
				depth,
				in_string: true,
				escaped,
			} => State::Nested {
				depth,
				in_string: escaped || byte != b'"',
				escaped: !escaped && byte == b'\\',
			},
			State::Nested { depth, .. } => {
				let depth = match byte {
					b'{' | b'[' => depth + 1,
					b'}' | b']' => depth - 1,
					_ => depth,
				};
				if depth == 0 {
					State::After
				} else {
					State::Nested {
						depth,
						in_string: byte == b'"',
						escaped: false,
					}
				}
			}
			State::After => Self::after(byte),
		}
	}

	/// Where the scanner stands after a value, at `byte`.
	fn after(byte: u8) -> State {
		match byte {
			b',' => State::Key { empty: false },
			b'}' => State::Closed,
			byte if byte.is_ascii_whitespace() => State::After,
			_ => State::Refused,
		}
	}

	/// Hold one more byte of the name or the value being read, while it fits.
	fn hold(&mut self, byte: u8, key: bool) {
		let held = if key { &mut self.key } else { &mut self.value };
		if held.len() < MAX_MEMBER_BYTES {
			held.push(byte);
		} else {
			self.over = true;
		}
	}

	/// Keep the member just read, unless it passed its bound, its name is
	/// taken, or the scanner holds as many as it keeps.
	fn keep(&mut self) {
		let key = String::from_utf8_lossy(&self.key);
		if self.over || self.members.len() >= MAX_MEMBERS || self.members.iter().any(|(held, _)| *held == key) {
			return;
		}
		let value = String::from_utf8_lossy(&self.value).into_owned();
		self.members.push((key.into_owned(), value));
	}
}

#[cfg(test)]
mod tests {
	use super::*;

	fn scan(line: &[u8]) -> Skipped {
		let mut scanner = Scanner::default();
		scanner.feed(line);
		scanner.finish()
	}

	#[test]
	fn the_scalar_members_are_read_wherever_they_stand() {
		let skipped = scan(br#"{"jsonrpc":"2.0","result":{"a":[1,"}"]},"id":3}"#);
		assert_eq!(skipped.member("id"), Some("3"));
		assert_eq!(skipped.member("jsonrpc"), Some("\"2.0\""));
		assert_eq!(skipped.member("result"), None);
	}

	#[test]
	fn a_string_holding_quotes_backslashes_and_braces_does_not_end_early() {
		let skipped = scan(br#"{ "method" : "a\"b\\}" , "id" : 7 , "params" : {"x":"\"}"} }"#);
		assert_eq!(skipped.member("method"), Some(r#""a\"b\\}""#));
		assert_eq!(skipped.member("id"), Some("7"));
	}

	#[test]
	fn a_line_cut_before_its_close_holds_nothing() {
		assert_eq!(scan(br#"{"id":7,"method":"ask","params":{"x":"#), Skipped::default());
		assert_eq!(scan(br#"{"id":7"#), Skipped::default());
	}

	#[test]
	fn a_line_that_is_not_one_object_holds_nothing() {
		assert_eq!(scan(br#"[1,2]"#), Skipped::default());
		assert_eq!(scan(b"xyz"), Skipped::default());
		assert_eq!(scan(br#"{"id":7} {"id":8}"#), Skipped::default());
		assert_eq!(scan(br#"{"id":7,}"#), Skipped::default());
	}

	#[test]
	fn feeding_a_byte_at_a_time_reads_what_the_whole_line_does() {
		let line = br#"{"id":12,"params":{"a":["]",{"b":null}]},"method":"x","ok":true}"#;
		let mut scanner = Scanner::default();
		for byte in line {
			scanner.feed(std::slice::from_ref(byte));
		}
		let skipped = scanner.finish();
		assert_eq!(skipped, scan(line));
		assert_eq!(skipped.member("method"), Some("\"x\""));
		assert_eq!(skipped.member("ok"), Some("true"));
	}

	#[test]
	fn a_value_past_the_bound_is_not_kept_and_the_members_after_it_are() {
		let text = "x".repeat(MAX_MEMBER_BYTES);
		let count = "1".repeat(MAX_MEMBER_BYTES + 1);
		let line = format!(r#"{{"text":"{text}","count":{count},"id":9}}"#);
		let skipped = scan(line.as_bytes());
		assert_eq!(skipped.member("text"), None);
		assert_eq!(skipped.member("count"), None);
		assert_eq!(skipped.member("id"), Some("9"));
	}

	#[test]
	fn the_first_of_two_members_with_one_name_is_kept() {
		assert_eq!(scan(br#"{"id":1,"id":2}"#).member("id"), Some("1"));
	}

	#[test]
	fn a_string_member_reads_as_its_text() {
		let skipped = scan(br#"{"type":"a\"b","id":7}"#);
		assert_eq!(skipped.text("type").as_deref(), Some("a\"b"));
		assert_eq!(skipped.text("id"), None);
	}
}
