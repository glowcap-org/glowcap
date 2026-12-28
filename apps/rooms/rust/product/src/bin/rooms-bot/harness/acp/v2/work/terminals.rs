//! The terminals a tool call runs its commands in. An agent reports a
//! terminal apart from the call that holds it: `terminal_update` says what
//! the terminal runs and how it exited, and `terminal_output_chunk` adds
//! what it wrote, as base64. The call's content names each terminal it
//! holds, and the text its terminals printed joins the call's result when
//! the call ends. A terminal can write before any call names it, so its
//! output waits for the call until the work ends. Neither update is a step
//! of its own.
use super::{AudienceLimit, Key, MAX_CALL_CONTENT_BYTES, Work, retained};
use crate::bot::harness::{Act, acp::bounds::MAX_TERMINALS, lines::str_at};
use rooms_application::{base64, live::terminal};
use serde_json::Value;
use std::collections::HashMap;

/// A terminal the work holds, which owns what it wrote for its whole life.
#[derive(Default)]
pub(super) struct Terminal {
	/// The call whose content named it, none while it waits for one.
	call: Option<Key>,
	/// What it wrote, as its updates left it.
	output: Vec<u8>,
	/// Whether some of what it wrote was dropped.
	cut: bool,
}

impl Terminal {
	/// Whether the call `call` holds the terminal.
	pub(super) fn held_by(&self, call: &Key) -> bool {
		self.call.as_ref() == Some(call)
	}

	/// Whether no call has named the terminal yet.
	pub(super) fn waiting(&self) -> bool {
		self.call.is_none()
	}

	/// The space the terminal `key` takes.
	fn size(&self, key: &Key) -> usize {
		retained::terminal_id(key) + self.output.len()
	}
}

/// What one terminal update says the terminal wrote.
struct Written {
	/// The bytes written, or none when they are not base64.
	bytes: Option<Vec<u8>>,
	/// Whether the bytes are the terminal's whole output so far, which
	/// replaces what it wrote before.
	whole: bool,
	/// Whether the agent says it dropped some of the output.
	truncated: bool,
}

impl Written {
	/// Put what was written into `terminal`, beside `others` bytes its call
	/// holds in content and other terminals. Bytes that would pass
	/// [`MAX_CALL_CONTENT_BYTES`] with them are dropped, as are bytes that
	/// are not base64, and either leaves the terminal cut.
	fn apply(self, terminal: &mut Terminal, others: usize) {
		terminal.cut |= self.truncated;
		let Some(bytes) = self.bytes else {
			// tolerant: output that is not base64 is dropped, and the call
			// ends as a trimmed body.
			terminal.cut = true;
			return;
		};
		let kept = if self.whole { 0 } else { terminal.output.len() };
		if others.saturating_add(kept).saturating_add(bytes.len()) > MAX_CALL_CONTENT_BYTES {
			// tolerant: a call's content is capped, and a longer output ends
			// as a trimmed body.
			terminal.cut = true;
			return;
		}
		if self.whole {
			terminal.output.clear();
		}
		terminal.output.extend_from_slice(&bytes);
	}
}

/// The terminals the content of `fields` names, in order.
pub(super) fn named(fields: &Value) -> Vec<String> {
	fields
		.get("content")
		.and_then(Value::as_array)
		.into_iter()
		.flatten()
		.filter(|content| str_at(content, "/type") == Some("terminal"))
		.filter_map(|content| str_at(content, "/terminalId"))
		.map(str::to_owned)
		.collect()
}

/// `end` with the text the call's terminals `held` printed, a line apart
/// after the text the call carries, in the order the call holds them. A
/// terminal that dropped some of its output leaves the end trimmed.
pub(super) fn with_output(end: Act, held: &[Key], terminals: &HashMap<Key, Terminal>) -> Act {
	let Act::End {
		key,
		failed,
		result,
		cut,
	} = end
	else {
		return end;
	};
	let held: Vec<&Terminal> = held.iter().filter_map(|id| terminals.get(id)).collect();
	let printed = held.iter().map(|terminal| terminal::printed(&terminal.output));
	let texts: Vec<String> = std::iter::once(result)
		.chain(printed)
		.filter(|text| !text.is_empty())
		.collect();
	Act::End {
		key,
		failed,
		result: texts.join("\n"),
		cut: cut || held.iter().any(|terminal| terminal.cut),
	}
}

impl Work {
	/// A `terminal_output_chunk` of the session `owner`: what the terminal
	/// wrote since its last update.
	pub(super) fn terminal_wrote(&mut self, update: &Value, owner: Option<&str>) -> Result<(), AudienceLimit> {
		let (Some(id), Some(data)) = (str_at(update, "/terminalId"), str_at(update, "/data")) else {
			return Ok(());
		};
		let written = Written {
			bytes: base64::decode(data),
			whole: false,
			truncated: false,
		};
		self.write(&Key::new(owner, id), written)
	}

	/// Whether `update`, of the session `owner`, names a call under way or a
	/// terminal one holds. Such an update shows the agent at work even when
	/// it shows a reader nothing new.
	pub(super) fn at_work(&self, update: &Value, owner: Option<&str>) -> bool {
		let under_way = |call: &Key| self.calls.get(call).is_some_and(|call| !call.ended());
		let call = str_at(update, "/toolCallId").map(|id| Key::new(owner, id));
		let terminal = str_at(update, "/terminalId").map(|id| Key::new(owner, id));
		call.as_ref().is_some_and(under_way)
			|| terminal
				.and_then(|terminal| self.terminals.get(&terminal)?.call.as_ref())
				.is_some_and(under_way)
	}

	/// A `terminal_update` of the session `owner`. Only the whole output it may carry is read,
	/// because the call that holds the terminal says what it ran and how it
	/// ended.
	pub(super) fn terminal_updated(&mut self, update: &Value, owner: Option<&str>) -> Result<(), AudienceLimit> {
		let (Some(id), Some(output)) = (str_at(update, "/terminalId"), update.get("output")) else {
			return Ok(());
		};
		let Some(data) = str_at(output, "/data") else {
			return Ok(());
		};
		let written = Written {
			bytes: base64::decode(data),
			whole: true,
			truncated: output.get("truncated") == Some(&Value::Bool(true)),
		};
		self.write(&Key::new(owner, id), written)
	}

	/// What the terminal `key` wrote, which it keeps whether a call holds it
	/// or it waits for one. Past [`MAX_TERMINALS`], a terminal no call named
	/// is dropped.
	fn write(&mut self, key: &Key, written: Written) -> Result<(), AudienceLimit> {
		if !self.terminals.contains_key(key) {
			if self.terminals.len() >= MAX_TERMINALS {
				// tolerant: the call that names a terminal past the cap ends
				// as a trimmed body.
				return Ok(());
			}
			self.hold(key.clone(), Terminal::default())?;
		}
		let Some(terminal) = self.terminals.get_mut(key) else {
			return Ok(());
		};
		let previous = terminal.output.len();
		let call = terminal.call.as_ref().and_then(|call| self.calls.get_mut(call));
		let others = call.as_ref().map_or(0, |call| call.content_bytes - previous);
		written.apply(terminal, others);
		let next = terminal.output.len();
		if let Some(call) = call {
			call.content_bytes = others + next;
		}
		if self.separate_audiences {
			retained::replace(&mut self.work_bytes, previous, next)?;
		}
		Ok(())
	}

	/// Tie each terminal in `named`, by its id in the call's session, to the
	/// call `key`, whose bound then holds what the terminal wrote. What a
	/// waiting terminal wrote past that bound is dropped. A terminal the work
	/// cannot hold, because [`MAX_TERMINALS`] are held, leaves the call
	/// trimmed.
	pub(super) fn tie(&mut self, key: &Key, named: Vec<String>) -> Result<(), AudienceLimit> {
		for id in named {
			let id = Key::new(key.owner.as_deref(), &id);
			let full = self.terminals.len() >= MAX_TERMINALS;
			let Some(call) = self.calls.get_mut(key) else {
				return Ok(());
			};
			match self.terminals.get_mut(&id) {
				Some(terminal) if !terminal.waiting() => {}
				Some(terminal) => {
					terminal.call = Some(key.clone());
					let size = terminal.output.len();
					if call.content_bytes.saturating_add(size) > MAX_CALL_CONTENT_BYTES {
						// tolerant: a call's content is capped, and a longer
						// output ends as a trimmed body.
						terminal.output = Vec::new();
						terminal.cut = true;
						if self.separate_audiences {
							self.work_bytes -= size;
						}
					}
					call.content_bytes += terminal.output.len();
					call.terminals.push(id);
				}
				// tolerant: what a terminal past the cap writes is dropped,
				// and the call ends as a trimmed body.
				None if full => call.cut = true,
				None => {
					call.terminals.push(id.clone());
					let held = Terminal {
						call: Some(key.clone()),
						..Terminal::default()
					};
					self.hold(id, held)?;
				}
			}
		}
		Ok(())
	}

	/// Hold the terminal `key`, charging its space when audiences are kept
	/// apart.
	fn hold(&mut self, key: Key, terminal: Terminal) -> Result<(), AudienceLimit> {
		if self.separate_audiences {
			retained::replace(&mut self.work_bytes, 0, terminal.size(&key))?;
		}
		self.terminals.insert(key, terminal);
		Ok(())
	}

	/// Forget each terminal `gone` says, by its key and state, releasing its
	/// space.
	pub(super) fn forget_terminals(&mut self, gone: impl Fn(&Key, &Terminal) -> bool) {
		let separate = self.separate_audiences;
		let work_bytes = &mut self.work_bytes;
		self.terminals.retain(|id, terminal| {
			if !gone(id, terminal) {
				return true;
			}
			if separate {
				*work_bytes -= terminal.size(id);
			}
			false
		});
	}
}
