//! ACP messages shared by the adapter and its harness plug.
pub(crate) mod rpc;
use rpc::Refusal;

/// The refusal a model provider's HTTP `status` means, with `message` as its
/// words, or none for a status with no fixed meaning.
pub(crate) fn provider_refusal(status: u64, message: &str) -> Option<Refusal> {
	let kind = match status {
		401 | 403 => return Some(Refusal::new(rpc::AUTH_REQUIRED, message)),
		429 => "rate_limited",
		503 | 529 => "overloaded",
		500..=599 => "provider_error",
		_ => return None,
	};
	Some(Refusal::new(rpc::INTERNAL_ERROR, message).of_kind(kind))
}
