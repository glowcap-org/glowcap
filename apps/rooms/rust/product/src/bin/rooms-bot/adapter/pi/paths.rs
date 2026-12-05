//! How Pi names a file and how a git patch names it. Pi's tools take the
//! path a model wrote and resolve it before they act, and ACP names files
//! by absolute path, so the plug resolves each path by Pi's rules: Unicode
//! spaces read as spaces, a leading `@` is dropped, `~` is Pi's home, a
//! `file://` URL is its path, and the rest resolves from the session's
//! directory. Pi's read tool also tries spellings macOS gives screenshots
//! when the file is missing, which takes the file system and is not
//! followed here.
use std::path::{Component, Path, PathBuf};

/// The directories a path Pi was given resolves from.
#[derive(Default)]
pub struct Dirs {
	/// The session's directory.
	pub cwd: PathBuf,
	/// Pi's home, which `~` names. Pi reads it from `HOME`.
	pub home: Option<PathBuf>,
}

impl Dirs {
	/// `path` as Pi resolves it, absolute and without `.` or `..`.
	pub fn absolute(&self, path: &str) -> String {
		let spaced: String = path.chars().map(|c| if unicode_space(c) { ' ' } else { c }).collect();
		let bare = spaced.strip_prefix('@').unwrap_or(&spaced);
		let named = match (&self.home, bare) {
			(Some(home), "~") => home.clone(),
			// Joined as text, so a rest that starts with `/` stays under home.
			(Some(home), _) if let Some(rest) = bare.strip_prefix("~/") => {
				PathBuf::from(format!("{}/{rest}", home.display()))
			}
			_ => bare
				.strip_prefix("file://")
				.and_then(decoded)
				.map_or_else(|| PathBuf::from(bare), PathBuf::from),
		};
		normal(&self.cwd.join(named)).to_string_lossy().into_owned()
	}
}

/// The spaces Pi reads as an ordinary space.
fn unicode_space(c: char) -> bool {
	matches!(
		c,
		'\u{00A0}' | '\u{2000}'..='\u{200A}' | '\u{202F}' | '\u{205F}' | '\u{3000}'
	)
}

/// A `file://` URL's path with its escapes decoded, or none when it names
/// a host other than `localhost`, which a URL reads as none, or decodes to
/// no text.
fn decoded(url: &str) -> Option<String> {
	let url = url.strip_prefix("localhost").unwrap_or(url);
	let rest = url.strip_prefix('/')?;
	let mut bytes = vec![b'/'];
	let mut input = rest.bytes();
	while let Some(byte) = input.next() {
		if byte != b'%' {
			bytes.push(byte);
			continue;
		}
		let high = char::from(input.next()?).to_digit(16)?;
		let low = char::from(input.next()?).to_digit(16)?;
		bytes.push(u8::try_from(high * 16 + low).ok()?);
	}
	String::from_utf8(bytes).ok()
}

/// `path` with `.` dropped and each `..` taking off the name before it, as
/// Node's `path.resolve` writes it.
fn normal(path: &Path) -> PathBuf {
	let mut normal = PathBuf::new();
	for component in path.components() {
		match component {
			Component::CurDir => {}
			Component::ParentDir => {
				normal.pop();
			}
			component => normal.push(component),
		}
	}
	normal
}

/// The headers of a git patch of one changed file at `path`, which name it
/// on both sides. A name with a space ends with a tab on the `---` and
/// `+++` lines, as git writes it.
pub fn git_headers(path: &str) -> String {
	let quoted = git_quoted(path);
	let tab = if path.contains(' ') { "\t" } else { "" };
	format!("diff --git {quoted} {quoted}\n--- {quoted}{tab}\n+++ {quoted}{tab}\n")
}

/// A path as git writes it in a patch: in double quotes with C escapes
/// when it holds a quote, a backslash, a control character, or a byte
/// outside ASCII, and as it is otherwise.
fn git_quoted(path: &str) -> String {
	let plain = |byte: &u8| byte.is_ascii() && !byte.is_ascii_control() && !matches!(byte, b'"' | b'\\');
	if path.as_bytes().iter().all(plain) {
		return path.to_owned();
	}
	let mut quoted = String::from("\"");
	for byte in path.bytes() {
		match byte {
			b'"' => quoted.push_str("\\\""),
			b'\\' => quoted.push_str("\\\\"),
			0x07 => quoted.push_str("\\a"),
			0x08 => quoted.push_str("\\b"),
			b'\t' => quoted.push_str("\\t"),
			b'\n' => quoted.push_str("\\n"),
			0x0b => quoted.push_str("\\v"),
			0x0c => quoted.push_str("\\f"),
			b'\r' => quoted.push_str("\\r"),
			byte if plain(&byte) => quoted.push(char::from(byte)),
			byte => quoted.push_str(&format!("\\{byte:03o}")),
		}
	}
	quoted.push('"');
	quoted
}

#[cfg(test)]
mod tests;
