//! A request can select work from a host-authored plan. It cannot supply a
//! command, profile, file path, nickname replacement or deletion instruction.
use alloc::string::String;
use serde::{Deserialize, Serialize};

pub const MAX_VIEW: usize = 256 * 1024;
#[derive(Serialize, Deserialize, Debug, PartialEq, Eq)]
#[serde(tag = "action", rename_all = "lowercase", deny_unknown_fields)]
pub enum Action {
	Check,
	Pause,
	Resume,
	Cancel,
	Repair { node: String },
}
#[derive(Serialize, Deserialize, Debug)]
#[serde(deny_unknown_fields)]
pub struct Request {
	pub revision: String,
	pub work: Action,
}
impl Request {
	/// The directory and the host both check the same published offer.
	pub fn allowed(&self, view: &serde_json::Value) -> bool {
		view["revision"] == self.revision
			&& match self.work {
				Action::Pause => view["pause"] == true,
				Action::Cancel => view["cancel"] == true,
				Action::Resume => view["resume"].is_array(),
				Action::Repair { .. } => view["repair"] == true,
				Action::Check => view["accepting"] == true,
			}
	}
	pub fn parse(input: &str) -> Option<Self> {
		if input.len() > 1024 {
			return None;
		}
		let request: Self = serde_json::from_str(input).ok()?;
		if request.revision.len() != 32 || !request.revision.bytes().all(|b| b.is_ascii_hexdigit()) {
			return None;
		}
		if let Action::Repair { node } = &request.work
			&& (node.is_empty() || node.len() > 160 || node.chars().any(char::is_control))
		{
			return None;
		}
		Some(request)
	}
}

#[cfg(test)]
mod tests {
	use super::*;
	use alloc::string::ToString;
	#[test]
	fn requests_cannot_supply_deployment_inputs() {
		let revision = "a".repeat(32);
		for work in [
			serde_json::json!({"action":"delete"}),
			serde_json::json!({"action":"repair","node":"owner","profile":"x"}),
			serde_json::json!({"action":"repair","node":"\n"}),
		] {
			assert!(Request::parse(&serde_json::json!({"revision":revision,"work":work}).to_string()).is_none());
		}
		let req = Request {
			revision,
			work: Action::Repair { node: "bot/one".into() },
		};
		assert_eq!(
			Request::parse(&serde_json::to_string(&req).unwrap()).unwrap().work,
			req.work
		);
	}
}
