//! The text a terminal's bytes print, for a place that shows no terminal,
//! such as a tool call's result. A place that shows the terminal reads the
//! bytes with `Screen`, which draws them.
use super::parse::{Action, Parser};
use alloc::string::String;

/// The text `bytes` print, read by the terminal's own reader. A printed
/// character is kept and a sequence prints nothing, so color and a title
/// leave no trace. A line feed ends a line and a tab is kept. A carriage
/// return goes back to the start of the line, so what prints after it
/// replaces the line, and a progress bar reads as its last frame. Every
/// other control is dropped. Bytes that are not a character read as the
/// replacement character, and a character the bytes never finish prints
/// nothing. The text holds no screen, so it does not wrap and a sequence
/// that moves the cursor moves nothing.
pub fn printed(bytes: &[u8]) -> String {
	let mut parser = Parser::default();
	let mut text = String::with_capacity(bytes.len());
	// Where the line being printed starts, and whether a carriage return
	// came since anything printed on it.
	let mut line = 0;
	let mut returned = false;
	for byte in bytes {
		parser.advance(*byte, &mut |action| {
			let ch = match action {
				Action::Print(ch) => ch,
				Action::Control(b'\t') => '\t',
				Action::Control(b'\n') => {
					returned = false;
					text.push('\n');
					line = text.len();
					return;
				}
				Action::Control(b'\r') => {
					returned = true;
					return;
				}
				Action::Control(_) | Action::Escape(_) | Action::Sequence { .. } => return,
			};
			if core::mem::take(&mut returned) {
				text.truncate(line);
			}
			text.push(ch);
		});
	}
	text
}
