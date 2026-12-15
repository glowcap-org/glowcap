//! Account for the ACP work kept open for patches and late requests.
use super::{AudienceLimit, Key};
use serde_json::{Map, Value};

pub(in crate::bot::harness::acp::v2) const MAX_WORK_BYTES: usize = 4 * crate::bot::runner::MAX_LINE_BYTES;

// Charge structural costs as well as string contents so a frame full of
// small values cannot reserve many times its byte length after parsing.
const VALUE_BYTES: usize = 2 * std::mem::size_of::<Value>();

pub(super) fn replace(total: &mut usize, previous: usize, next: usize) -> Result<(), AudienceLimit> {
	*total = *total - previous + next;
	within(*total)
}

/// Whether `total` bytes of work fit the budget.
pub(super) fn within(total: usize) -> Result<(), AudienceLimit> {
	if total > MAX_WORK_BYTES {
		return Err(AudienceLimit::CurrentWork);
	}
	Ok(())
}

/// The space a held terminal's key takes, without what it wrote.
pub(super) fn terminal_id(key: &Key) -> usize {
	2 * VALUE_BYTES + key.len()
}

pub(super) fn call_id(key: &Key) -> usize {
	// The map key, the held toolCallId, and a potential deferred edit.
	5 * VALUE_BYTES + 3 * key.len()
}

/// The space a held subagent takes: its id and the texts it holds.
pub(super) fn subagent<'a>(id: &str, texts: impl IntoIterator<Item = &'a str>) -> usize {
	VALUE_BYTES + id.len() + texts.into_iter().map(str::len).sum::<usize>()
}

fn value_size(value: &Value) -> usize {
	VALUE_BYTES
		+ match value {
			Value::String(text) => text.len(),
			Value::Array(values) => values.iter().map(value_size).sum(),
			Value::Object(fields) => fields.iter().map(|(name, value)| name.len() + value_size(value)).sum(),
			_ => 0,
		}
}

/// Extra space needed when content is appended to the held array.
pub(super) fn append(bytes: &mut usize, held: Option<&Value>, content: &Value) {
	*bytes += value_size(content);
	match held {
		Some(Value::Array(_)) => {}
		Some(other) => *bytes = *bytes - value_size(other) + VALUE_BYTES,
		None => *bytes += "content".len() + VALUE_BYTES,
	}
}

/// Replace the fields in the patch. An object in `_meta` patches its keys,
/// and null removes a field. Only changed values need to be measured.
pub(super) fn merge(held: &mut Map<String, Value>, patch: &Map<String, Value>, mut bytes: Option<&mut usize>) {
	for (name, value) in patch.iter().filter(|(name, _)| *name != "toolCallId") {
		match (held.get_mut(name), value) {
			(previous, Value::Null) => {
				if let (Some(bytes), Some(previous)) = (bytes.as_deref_mut(), previous) {
					*bytes -= name.len() + value_size(previous);
				}
				held.remove(name);
			}
			(Some(Value::Object(inner)), Value::Object(meta)) if name == "_meta" => {
				merge(inner, meta, bytes.as_deref_mut());
			}
			(previous, value) => {
				if let Some(bytes) = bytes.as_deref_mut() {
					*bytes = *bytes - previous.map_or(0, |previous| name.len() + value_size(previous))
						+ name.len()
						+ value_size(value);
				}
				held.insert(name.clone(), value.clone());
			}
		}
	}
}
