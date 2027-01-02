//! The workspace owner can restore admission through the local socket.
//! Reading or restoring the limit must not need a workspace call.
use super::Failure;
use glowcap::Host;
use serde_json::{Value, json};
use std::num::NonZeroU64;

pub(super) fn execute(host: &Host, startup: Option<NonZeroU64>, limit: Option<&str>) -> Result<Value, Failure> {
	if let Some(change) = limit {
		let active = host.memory_limit().map_err(Failure::uncertain)?;
		let refused = |reason: String| {
			let limit = active.map_or_else(|| "unlimited".to_owned(), |n| format!("{n} bytes"));
			Failure::invalid(format!("{reason}. Current limit: {limit}"))
		};
		let requested = match change {
			"startup" => startup,
			text => {
				let bytes = text
					.parse::<NonZeroU64>()
					.ok()
					.filter(|_| text.bytes().all(|b| b.is_ascii_digit()))
					.ok_or_else(|| refused("Use a positive byte count or startup".into()))?;
				if let Some(max) = startup
					&& bytes > max
				{
					return Err(refused(format!("The startup ceiling is {max} bytes")));
				}
				Some(bytes)
			}
		};
		if requested != active {
			host.set_memory_limit(requested).map_err(|e| refused(e.to_string()))?;
		}
	}
	// Preserve all 64 bits for readers that use JavaScript numbers.
	Ok(json!({
		"ok": true, "service": "session",
		"startup_bytes": startup.map(|n| n.to_string()),
		"limit_bytes": host.memory_limit().map_err(Failure::uncertain)?.map(|n| n.to_string()),
		"allocated_bytes": host.memory_allocated().map_err(Failure::uncertain)?.to_string(),
		"least_bytes": host.least_memory_limit().map_err(Failure::uncertain)?.to_string(),
		"refusing": host.memory_standing().map_err(Failure::uncertain)?.refusing,
	}))
}
