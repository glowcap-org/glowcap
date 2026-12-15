//! Reading helpers the adapters share: one JSON object per line, UUID checks
//! for session ids, the hunks of a unified diff, the code inside a fenced
//! block, and the one-line cut of an agent's error output.
use serde_json::Value;

/// The longest error line the bot quotes from an agent, in characters.
const LINE_CHARS: usize = 80;

/// The JSON object a line holds. Anything else is not a harness event.
pub fn parse(line: &str) -> Option<Value> {
	serde_json::from_str::<Value>(line).ok().filter(Value::is_object)
}

/// One JSON value as a line of a harness's input.
pub fn line(value: &Value) -> String {
	let mut line = value.to_string();
	line.push('\n');
	line
}

/// What a tool returned: a text, or the text blocks of a list, one per line.
/// Other blocks carry nothing a transcript draws.
pub fn returned(content: Option<&Value>) -> String {
	match content {
		Some(Value::String(text)) => text.clone(),
		Some(Value::Array(blocks)) => texts(blocks),
		_ => String::new(),
	}
}

/// The text blocks among `blocks`, one per line.
pub fn texts<'a>(blocks: impl IntoIterator<Item = &'a Value>) -> String {
	text_blocks(blocks).collect::<Vec<_>>().join("\n")
}

/// The text of each text block among `blocks`, in order.
pub fn text_blocks<'a>(blocks: impl IntoIterator<Item = &'a Value>) -> impl Iterator<Item = &'a str> {
	blocks
		.into_iter()
		.filter(|block| str_at(block, "/type") == Some("text"))
		.filter_map(|block| str_at(block, "/text"))
}

/// The code inside `text` when the whole text is one fenced code block, and
/// the text itself otherwise. The block opens with a line of three or more
/// backticks and an optional info word. Its last line holds only backticks,
/// at least as many, and one line end may follow it. No line between them
/// would close the block.
pub fn unfenced(text: &str) -> &str {
	fenced(text).unwrap_or(text)
}

fn fenced(text: &str) -> Option<&str> {
	let body = text.strip_suffix('\n').unwrap_or(text);
	let (opening, rest) = body.split_once('\n')?;
	let ticks = backticks(opening);
	let info = opening.trim_start_matches('`').trim();
	if ticks < 3 || info.contains('`') || info.contains(char::is_whitespace) {
		return None;
	}
	let (inside, closing) = rest.rsplit_once('\n').unwrap_or(("", rest));
	let closes = |line: &str| line.len() >= ticks && backticks(line) == line.len();
	if !closes(closing) || inside.lines().any(closes) {
		return None;
	}
	Some(inside)
}

/// How many backticks `line` starts with.
fn backticks(line: &str) -> usize {
	line.bytes().take_while(|byte| *byte == b'`').count()
}

/// The string at a JSON pointer such as `/message/role`.
pub fn str_at<'a>(value: &'a Value, pointer: &str) -> Option<&'a str> {
	value.pointer(pointer).and_then(Value::as_str)
}

/// The hunks of a unified diff, from its first `@@` line on, without the
/// headers before it. A patch with no hunk has none.
pub fn hunks(patch: &str) -> Option<&str> {
	if patch.starts_with("@@") {
		return Some(patch);
	}
	let (at, _) = patch.match_indices("\n@@").next()?;
	patch.get(at + 1..)
}

/// Whether a harness session id has the 8-4-4-4-12 hexadecimal form every
/// supported harness uses. An id is untrusted input to a command line, so
/// nothing else is ever passed on.
pub fn is_uuid(id: &str) -> bool {
	id.len() == 36
		&& id.bytes().enumerate().all(|(at, byte)| match at {
			8 | 13 | 18 | 23 => byte == b'-',
			_ => byte.is_ascii_hexdigit(),
		})
}

/// The session to resume, when the stored one is well formed. A damaged
/// sessions file starts a fresh conversation instead of reaching a command line.
pub fn resumable(session: Option<&str>) -> Option<String> {
	session.filter(|id| is_uuid(id)).map(str::to_owned)
}

/// Text flattened to one line, its runs of white space as single spaces.
pub fn flatten(text: &str) -> String {
	text.split_whitespace().collect::<Vec<_>>().join(" ")
}

/// Text flattened to one line and cut to [`LINE_CHARS`].
fn shorten(text: &str) -> String {
	let flat = flatten(text);
	if flat.chars().count() <= LINE_CHARS {
		return flat;
	}
	let mut cut: String = flat.chars().take(LINE_CHARS - 3).collect();
	cut.push_str("...");
	cut
}

/// The line a failed exit reports. A signal explains itself, so stderr is not
/// quoted as its cause. A status with stderr text quotes the text, without the
/// warnings an agent prints on every run.
pub fn exit_detail(code: Option<i32>, stderr_tail: &str) -> String {
	let Some(code) = code else {
		return "the agent was ended by a signal".to_owned();
	};
	let errors: Vec<&str> = stderr_tail
		.lines()
		.map(str::trim)
		.filter(|line| !line.is_empty() && !line.starts_with("WARNING:"))
		.collect();
	if errors.is_empty() {
		return format!("the agent exited with status {code}");
	}
	shorten(&errors.join(" "))
}

#[cfg(test)]
pub fn words(invocation: &super::Invocation) -> Vec<String> {
	invocation
		.args
		.iter()
		.map(|arg| arg.to_string_lossy().into_owned())
		.collect()
}

#[cfg(test)]
mod tests {
	use super::*;

	#[test]
	fn session_ids_must_have_the_uuid_form() {
		assert!(is_uuid("01a1fcd3-8dff-72f3-987e-070caf3d1096"));
		for bad in [
			"",
			"garbage",
			"01a1fcd3-8dff-72f3-987e-070caf3d109",
			"--model=x-8dff-72f3-987e-070caf3d1096",
		] {
			assert!(!is_uuid(bad), "{bad}");
		}
		assert_eq!(resumable(Some("-p")), None);
	}

	#[test]
	fn an_exit_is_explained_by_its_status_and_not_by_a_warning() {
		let warning = "WARNING: proceeding, even though we could not create PATH aliases\n";
		assert_eq!(exit_detail(None, warning), "the agent was ended by a signal");
		assert_eq!(exit_detail(Some(1), warning), "the agent exited with status 1");
		assert_eq!(
			exit_detail(Some(1), &format!("{warning}Error: no rollout found\n")),
			"Error: no rollout found"
		);
	}

	#[test]
	fn an_error_line_is_one_short_line() {
		assert_eq!(shorten("ls  -la\n/"), "ls -la /");
		assert!(shorten(&"x".repeat(500)).chars().count() <= LINE_CHARS);
	}

	/// A text that is one fenced block reads as its code. A fence opens with
	/// three or more backticks and an optional info word, and closes with a
	/// line of at least as many backticks, so a longer fence holds a shorter
	/// one.
	#[test]
	fn a_text_that_is_one_fenced_block_reads_as_its_code() {
		for (text, code) in [
			("```\n1\tbot-host\n```", "1\tbot-host"),
			("```\n1\tbot-host\n```\n", "1\tbot-host"),
			("```console\n$ ls\nREADME\n```", "$ ls\nREADME"),
			("````\n```\nnested\n```\n````", "```\nnested\n```"),
			("```\n```", ""),
		] {
			assert_eq!(unfenced(text), code, "{text:?}");
		}
	}

	/// Anything but one whole fenced block at the start of its line reads as
	/// written.
	#[test]
	fn a_text_that_is_not_one_fenced_block_reads_as_written() {
		for text in [
			"plain words",
			"The file:\n```\nx\n```",
			"```\na\n```\n```\nb\n```",
			"```\nunclosed",
			"  ```\nindented\n  ```",
			"~~~\ntildes\n~~~",
			"```\nshort\n``",
			"```a b\ntwo words\n```",
			"```\n```\n```",
		] {
			assert_eq!(unfenced(text), text, "{text:?}");
		}
	}

	#[test]
	fn only_objects_parse() {
		assert!(parse("[1]").is_none());
		assert!(parse("not json").is_none());
		assert!(parse("{}").is_some());
	}
}
