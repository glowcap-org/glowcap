//! Live objects as the page draws them, read by their kinds' own code.
use rooms_application::live::{
	Live,
	terminal::{Terminal, drawing},
};
use wasm_bindgen::prelude::*;

/// A terminal's state as the page draws it, or nothing when the state is
/// not one the terminal kind holds. The page reads the drawing and never
/// the bytes, so one screen reads every escape sequence.
#[wasm_bindgen(js_name = terminalDrawing)]
pub fn terminal_drawing(state: &str) -> Option<String> {
	let terminal: Terminal = serde_json::from_str(state).ok()?;
	terminal.check().ok()?;
	serde_json::to_string(&drawing::draw(&terminal)).ok()
}
