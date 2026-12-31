//! IRC's bounded line grammar and casemapping. IRC is an edge protocol,
//! never a CapTP netlayer: this knows nothing about sockets, rooms,
//! capabilities, or reconnect policy. The 512-byte ceiling includes CRLF.
use alloc::{
	string::{String, ToString},
	vec::Vec,
};

pub const LINE_BYTES: usize = 512;
const MAX_PARAMS: usize = 15;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Message {
	pub prefix: Option<String>,
	pub command: String,
	pub params: Vec<String>,
}

impl Message {
	/// The last parameter, the trailing one when the line had it.
	pub fn last(&self) -> Option<&str> {
		self.params.last().map(String::as_str)
	}
	pub fn param(&self, at: usize) -> Option<&str> {
		self.params.get(at).map(String::as_str)
	}
	pub fn is(&self, command: &str) -> bool {
		self.command == command
	}
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Error {
	ForbiddenByte,
	TooLong,
	TagsWithoutCommand,
	PrefixWithoutCommand,
	Prefix,
	Command,
	TooManyParams,
	ParamSpaces,
	EndedMidLine,
	NotUtf8,
}

impl core::fmt::Display for Error {
	fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
		f.write_str(match self {
			Self::ForbiddenByte => "IRC line contains a forbidden byte",
			Self::TooLong => "IRC line exceeds 512 bytes",
			Self::TagsWithoutCommand => "IRC tags have no command",
			Self::PrefixWithoutCommand => "IRC prefix has no command",
			Self::Prefix => "IRC prefix is malformed",
			Self::Command => "IRC command is malformed",
			Self::TooManyParams => "IRC line has more than 15 parameters",
			Self::ParamSpaces => "only the final IRC parameter may contain spaces",
			Self::EndedMidLine => "IRC stream ended mid-line",
			Self::NotUtf8 => "IRC line is not UTF-8",
		})
	}
}
impl core::error::Error for Error {}

fn valid_command(command: &str) -> bool {
	!command.is_empty()
		&& (command.bytes().all(|b| b.is_ascii_uppercase())
			|| (command.len() == 3 && command.bytes().all(|b| b.is_ascii_digit())))
}

/// Parse one IRC payload without its CRLF. Rooms uses no message tags, so a
/// line's tags are passed over. An unknown command remains data, and consumers
/// decide which subset they understand.
pub fn parse_line(line: &str) -> Result<Message, Error> {
	if line.len() + 2 > LINE_BYTES {
		return Err(Error::TooLong);
	}
	parse(line)
}

/// Read a line [`LineReader`] framed from a client of ours, which is UTF-8 or
/// refused.
pub fn read_line(payload: &[u8]) -> Result<Message, Error> {
	parse(core::str::from_utf8(payload).map_err(|_| Error::NotUtf8)?)
}

/// Read a line [`LineReader`] framed from another network's server. IRC fixes no
/// encoding, so a byte that is not UTF-8 in the final parameter, which holds
/// what somebody wrote, reads as the replacement character. Anywhere else it
/// would change a name or a command, so the line is refused.
pub fn hear_line(payload: &[u8]) -> Result<Message, Error> {
	let Err(error) = core::str::from_utf8(payload) else {
		return read_line(payload);
	};
	let words = payload.windows(2).position(|pair| pair == b" :");
	if words.is_none_or(|start| error.valid_up_to() < start) {
		return Err(Error::NotUtf8);
	}
	parse(&String::from_utf8_lossy(payload))
}

fn parse(line: &str) -> Result<Message, Error> {
	if line.is_empty() || line.bytes().any(|b| matches!(b, 0 | b'\r' | b'\n')) {
		return Err(Error::ForbiddenByte);
	}
	let mut rest = line;
	if let Some(tagged) = rest.strip_prefix('@') {
		let (fields, after_tags) = tagged.split_once(' ').ok_or(Error::TagsWithoutCommand)?;
		if fields.is_empty() {
			return Err(Error::TagsWithoutCommand);
		}
		rest = after_tags;
	}
	let mut prefix = None;
	if let Some(prefixed) = rest.strip_prefix(':') {
		let (name, after_prefix) = prefixed.split_once(' ').ok_or(Error::PrefixWithoutCommand)?;
		if name.is_empty() {
			return Err(Error::PrefixWithoutCommand);
		}
		prefix = Some(name.to_string());
		rest = after_prefix;
	}
	let (command, after) = rest.split_once(' ').unwrap_or((rest, ""));
	let command = command.to_ascii_uppercase();
	if !valid_command(&command) {
		return Err(Error::Command);
	}
	let mut params = Vec::new();
	let mut rest = after;
	while !rest.is_empty() {
		rest = rest.trim_start_matches(' ');
		if rest.is_empty() {
			break;
		}
		if let Some(trailing) = rest.strip_prefix(':') {
			params.push(trailing.to_string());
			break;
		}
		match rest.split_once(' ') {
			None => {
				params.push(rest.to_string());
				break;
			}
			Some((param, after_param)) => {
				params.push(param.to_string());
				rest = after_param;
			}
		}
	}
	if params.len() > MAX_PARAMS {
		return Err(Error::TooManyParams);
	}
	Ok(Message {
		prefix,
		command,
		params,
	})
}

/// Encode one IRC line, including CRLF. A prefix is the server side of the
/// shared vocabulary. Bridge writes omit it. The final parameter becomes
/// trailing when its form requires it.
pub fn encode_message(command: &str, params: &[&str], prefix: Option<&str>) -> Result<Vec<u8>, Error> {
	// Refuse before allocating or copying caller text. The wire limit includes
	// separators, optional prefix, trailing marker and CRLF.
	if params.len() > MAX_PARAMS {
		return Err(Error::TooManyParams);
	}
	let mut size = command
		.len()
		.saturating_add(2)
		.saturating_add(prefix.map_or(0, |value| value.len().saturating_add(2)));
	for (at, param) in params.iter().enumerate() {
		if size > LINE_BYTES || param.len() > LINE_BYTES {
			return Err(Error::TooLong);
		}
		let trailing = at + 1 == params.len() && (param.is_empty() || param.starts_with(':') || param.contains(' '));
		size = size.saturating_add(1 + param.len() + usize::from(trailing));
	}
	if size > LINE_BYTES {
		return Err(Error::TooLong);
	}
	let upper = command.to_ascii_uppercase();
	if !valid_command(&upper) {
		return Err(Error::Command);
	}
	if let Some(prefix) = prefix
		&& (prefix.is_empty() || prefix.bytes().any(|b| matches!(b, 0 | b'\r' | b'\n' | b' ')))
	{
		return Err(Error::Prefix);
	}
	let mut line = String::with_capacity(size);
	if let Some(prefix) = prefix {
		line.push(':');
		line.push_str(prefix);
		line.push(' ');
	}
	line.push_str(&upper);
	for (index, param) in params.iter().enumerate() {
		if param.bytes().any(|b| matches!(b, 0 | b'\r' | b'\n')) {
			return Err(Error::ForbiddenByte);
		}
		let last = index + 1 == params.len();
		let needs_trailing = param.is_empty() || param.starts_with(':') || param.contains(' ');
		if !last && needs_trailing {
			return Err(Error::ParamSpaces);
		}
		line.push(' ');
		if last && needs_trailing {
			line.push(':');
		}
		line.push_str(param);
	}
	line.push_str("\r\n");
	if line.len() > LINE_BYTES {
		return Err(Error::TooLong);
	}
	Ok(line.into_bytes())
}

/// Encode a client-to-server line: the narrow form a bridge writes, so a
/// caller cannot claim a server prefix by accident.
pub fn encode(command: &str, params: &[&str]) -> Result<Vec<u8>, Error> {
	encode_message(command, params, None)
}

/// Fold arbitrary byte chunks into complete lines while retaining only one
/// protocol-sized line. A truncated or overlong peer fails closed. What a line
/// says is for [`read_line`] or [`hear_line`].
#[derive(Default)]
pub struct LineReader {
	line: Vec<u8>,
}

impl LineReader {
	/// The lines `chunk` completes, in order and without their CRLF. An empty
	/// line is passed over, as RFC 1459 asks. An error ends the stream: nothing
	/// after it is trusted.
	pub fn feed(&mut self, chunk: &[u8]) -> Result<Vec<Vec<u8>>, Error> {
		let mut out = Vec::new();
		for &byte in chunk {
			if byte == b'\n' {
				let payload = match self.line.last() {
					Some(b'\r') => &self.line[..self.line.len() - 1],
					_ => &self.line[..],
				};
				if !payload.is_empty() {
					out.push(payload.to_vec());
				}
				self.line.clear();
				continue;
			}
			if self.line.len() >= LINE_BYTES - 1 {
				return Err(Error::TooLong);
			}
			self.line.push(byte);
		}
		Ok(out)
	}
	/// The stream ended: a partial line is a failure.
	pub fn end(&self) -> Result<(), Error> {
		if self.line.is_empty() {
			Ok(())
		} else {
			Err(Error::EndedMidLine)
		}
	}
}

/// RFC 1459's case-insensitive nickname and channel comparison.
pub fn fold(value: &str) -> String {
	value
		.chars()
		.map(|c| match c {
			'[' => '{',
			']' => '}',
			'\\' => '|',
			'^' => '~',
			other => other.to_ascii_lowercase(),
		})
		.collect::<String>()
		.to_lowercase()
}

pub fn nick_from_prefix(prefix: Option<&str>) -> Option<&str> {
	let prefix = prefix?;
	Some(prefix.split(['!', '@']).next().unwrap_or(prefix))
}

/// Join refusal numerics name the channel after the recipient nick. Text in
/// the explanation is never a second channel to retire.
pub fn refused_channel(message: &Message) -> Option<&str> {
	match message.command.as_str() {
		"403" | "405" | "471" | "473" | "474" | "475" | "476" | "477" => message.param(1),
		_ => None,
	}
}

/// Strip the status prefixes a NAMES row puts in front of a nick.
pub fn bare_names_nick(value: &str) -> &str {
	value.trim_start_matches(['~', '&', '@', '%', '+'])
}

/// The CTCP ACTION wrapping for a `/me`: one authority for the byte form,
/// so the outbound writer and the inbound translator cannot drift.
pub fn ctcp_action(text: &str) -> String {
	alloc::format!("\u{1}ACTION {text}\u{1}")
}

/// The text inside a CTCP ACTION, or `None` when the line is ordinary. A
/// missing trailing delimiter is tolerated: some clients omit it.
pub fn ctcp_action_text(raw: &str) -> Option<&str> {
	let inner = raw.strip_prefix("\u{1}ACTION ")?;
	Some(inner.trim_suffix('\u{1}'))
}

#[cfg(test)]
mod tests {
	use super::*;

	#[test]
	fn a_tagged_prefixed_line_parses_and_encodes_back() {
		let parsed = parse_line("@time=2024;x :nick!u@h PRIVMSG #room :hello there").unwrap();
		assert_eq!(parsed.prefix.as_deref(), Some("nick!u@h"));
		assert_eq!(parsed.command, "PRIVMSG");
		assert_eq!(parsed.params, ["#room", "hello there"]);
		assert_eq!(
			encode("privmsg", &["#room", "hello there"]).unwrap(),
			b"PRIVMSG #room :hello there\r\n"
		);
		assert_eq!(
			encode_message("001", &["nick", "welcome"], Some("fixture")).unwrap(),
			b":fixture 001 nick welcome\r\n"
		);
	}

	#[test]
	fn the_grammar_refuses_what_irc_refuses() {
		assert_eq!(parse_line("").unwrap_err(), Error::ForbiddenByte);
		assert_eq!(parse_line("PRIVMSG #a :\u{0}x").unwrap_err(), Error::ForbiddenByte);
		assert_eq!(parse_line("12 x").unwrap_err(), Error::Command);
		assert_eq!(parse_line("@ PRIVMSG").unwrap_err(), Error::TagsWithoutCommand);
		assert_eq!(encode("PRIVMSG", &["a b", "c"]).unwrap_err(), Error::ParamSpaces);
		let long = "x".repeat(LINE_BYTES);
		assert_eq!(parse_line(&long).unwrap_err(), Error::TooLong);
		assert_eq!(encode("PRIVMSG", &["#a", &long]).unwrap_err(), Error::TooLong);
	}

	#[test]
	fn the_reader_folds_chunks_into_lines_and_fails_closed() {
		let mut reader = LineReader::default();
		assert!(reader.feed(b"PING :a\r\nNOT").unwrap().len() == 1);
		let rest = reader.feed(b"ICE\n").unwrap();
		assert_eq!(rest, [b"NOTICE"]);
		assert!(reader.end().is_ok());
		assert!(reader.feed(b"\r\n\n").unwrap().is_empty());
		assert_eq!(reader.feed(&[b'x'; LINE_BYTES]).unwrap_err(), Error::TooLong);
		let mut mid = LineReader::default();
		mid.feed(b"PART").unwrap();
		assert_eq!(mid.end().unwrap_err(), Error::EndedMidLine);
	}

	#[test]
	fn words_in_another_encoding_are_heard_and_a_name_in_one_is_refused() {
		let said = b":ada!u@h PRIVMSG #cafe :caf\xe9";
		assert_eq!(hear_line(said).unwrap().param(1), Some("caf\u{fffd}"));
		assert_eq!(read_line(said).unwrap_err(), Error::NotUtf8);
		for name in [&b":ad\xe9 PRIVMSG #cafe :hi"[..], b":ada JOIN #caf\xe9"] {
			assert_eq!(hear_line(name).unwrap_err(), Error::NotUtf8);
		}
		let long = [&b":a PRIVMSG #c :"[..], &[0xe9; 490]].concat();
		assert_eq!(hear_line(&long).unwrap().param(1).unwrap().chars().count(), 490);
	}

	#[test]
	fn folding_and_prefixes_follow_rfc_1459() {
		assert_eq!(fold("Nick[]\\^"), "nick{}|~");
		assert_eq!(nick_from_prefix(Some("alice!u@example")), Some("alice"));
		assert_eq!(nick_from_prefix(Some("server.example")), Some("server.example"));
		assert_eq!(bare_names_nick("@+alice"), "alice");
		assert_eq!(ctcp_action_text(&ctcp_action("waves")), Some("waves"));
		assert_eq!(ctcp_action_text("\u{1}ACTION waves"), Some("waves"));
		assert_eq!(ctcp_action_text("waves"), None);
	}
}
