//! The built-in adapter can confirm a marked response's write to the provider
//! pipe. This private exchange reports transport delivery, not consumption.
use crate::bot::harness::lines;
use serde_json::{Value, json};

const KEY: &str = "dev.glowcap.answerWritten";
const METHOD: &str = "_glowcap/answerWritten";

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

pub fn notification(receipt: u64, written: bool) -> String {
	lines::line(&json!({"jsonrpc": "2.0", "method": METHOD, "params": {"receipt": receipt, "written": written}}))
}

/// Consume even a malformed private notification without publishing it as
/// agent output. Only a complete, unambiguously typed receipt can settle.
pub fn read(line: &str) -> Option<Option<(u64, bool)>> {
	if !line.contains(METHOD) {
		return None;
	}
	let value = lines::parse(line)?;
	if value["method"].as_str() != Some(METHOD) || value.get("id").is_some() {
		return None;
	}
	let params = &value["params"];
	Some(params["receipt"].as_u64().zip(params["written"].as_bool()))
}
