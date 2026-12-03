//! Plain text a kind shows on one line: a title, a name, a path. It is
//! bounded, and it holds no character that acts on the text around it.
use crate::text::carries_control_or_direction;

/// The longest title a kind shows. A title is one line in a narrow place.
pub const MAX_TITLE_BYTES: usize = 200;
/// The most bytes one byte of plain text takes written as JSON text: a quote
/// or a backslash is two.
pub const JSON_COST: usize = 2;

/// Why text is not plain within its bound. Each kind refuses it in its own
/// words.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum NotPlain {
	Size,
	Text,
}

/// Plain text that may run to several lines, such as a command: newlines and
/// tabs are kept, and no other character acts on the text around it.
pub fn check_lines(text: &str, max: usize) -> Result<(), NotPlain> {
	if text.len() > max {
		Err(NotPlain::Size)
	} else if text
		.chars()
		.any(|c| c != '\n' && c != '\t' && crate::text::is_control_or_direction(c))
	{
		Err(NotPlain::Text)
	} else {
		Ok(())
	}
}

pub fn check(text: &str, max: usize) -> Result<(), NotPlain> {
	if text.len() > max {
		Err(NotPlain::Size)
	} else if carries_control_or_direction(text) {
		Err(NotPlain::Text)
	} else {
		Ok(())
	}
}
