//! A request can select work from a host-authored plan. It cannot supply a
//! command, profile, file path, nickname replacement or deletion instruction.
use alloc::string::String;
use serde::{Deserialize, Serialize};

pub const MAX_VIEW: usize = 256 * 1024;
#[derive(Serialize, Deserialize, Debug, PartialEq, Eq)]
#[serde(tag = "action", rename_all = "lowercase", deny_unknown_fields)]
pub enum Action {
	Withdraw,
	Approve { node: String },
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
			&& match &self.work {
				Action::Withdraw => {
					view["active"]["request"].is_string()
						&& view["active"]["node"].is_string()
						&& view["offers"].as_object().is_some_and(|offers| offers.is_empty())
				}
				Action::Approve { node } => {
					view.get("active").is_some_and(serde_json::Value::is_null) && view["offers"][node] == true
				}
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
		if let Action::Approve { node } = &request.work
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
			serde_json::json!({"action":"approve","node":"owner","profile":"x"}),
			serde_json::json!({"action":"approve","node":"\n"}),
		] {
			assert!(Request::parse(&serde_json::json!({"revision":revision,"work":work}).to_string()).is_none());
		}
		let req = Request {
			revision,
			work: Action::Approve { node: "bot/one".into() },
		};
		assert_eq!(
			Request::parse(&serde_json::to_string(&req).unwrap()).unwrap().work,
			req.work
		);
	}
}
