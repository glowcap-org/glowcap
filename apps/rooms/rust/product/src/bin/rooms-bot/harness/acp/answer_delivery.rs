//! A marked response's provider write reports on the built-in adapter's
//! stderr, which is drained independently of ordered transcript output.
use serde_json::Value;
use std::io::{self, Write};

const KEY: &str = "dev.glowcap.answerWrittenStderr";
pub const START: u8 = 0x1e;
const PREFIX: &str = "\x1eGlowcap answer ";

pub fn offer(message: &mut Value) {
	message["_meta"][KEY] = Value::Bool(true);
}

pub fn offered(message: &Value) -> bool {
	message["_meta"][KEY].as_bool() == Some(true)
}

pub fn mark(response: &mut Value, receipt: u64) {
	response["_meta"][KEY] = receipt.into();
}

pub fn take_mark(response: &mut Value) -> Option<u64> {
	let delivery = response.get_mut("_meta")?.as_object_mut()?;
	let token = delivery.remove(KEY)?.as_u64();
	if delivery.is_empty()
		&& let Some(response) = response.as_object_mut()
	{
		response.remove("_meta");
	}
	token
}

pub fn report(receipt: u64, written: bool) {
	// best-effort: a missing receipt lets the client's write deadline settle it.
	let _ = writeln!(io::stderr().lock(), "{PREFIX}{receipt:016x} {}", u8::from(written));
}

pub fn read(line: &[u8]) -> Option<(u64, bool)> {
	let line = line.strip_prefix(PREFIX.as_bytes())?;
	let [hex @ .., b' ', written, b'\n'] = line else {
		return None;
	};
	if hex.len() != 16 || !hex.iter().all(u8::is_ascii_hexdigit) {
		return None;
	}
	let receipt = u64::from_str_radix(std::str::from_utf8(hex).ok()?, 16).ok()?;
	match written {
		b'0' => Some((receipt, false)),
		b'1' => Some((receipt, true)),
		_ => None,
	}
}
