//! A request can select work from a host-authored plan. It cannot supply a
//! command, profile, file path, nickname replacement or deletion instruction.
use alloc::string::String;
use serde::{Deserialize, Serialize};

/// A directory may relay only the public controller projection.
pub const REVIEW_FORMAT: &str = "rooms.review.v2";
pub const MAX_VIEW: usize = 256 * 1024;
pub const MAX_REQUEST: usize = 1024;
#[derive(Serialize, Deserialize, Debug, PartialEq, Eq)]
#[serde(tag = "action", rename_all = "lowercase", deny_unknown_fields)]
pub enum Action {
	Withdraw {},
	Approve { node: String },
}
#[derive(Serialize, Deserialize, Debug)]
#[serde(deny_unknown_fields)]
pub struct Request {
	pub revision: String,
	pub work: Action,
}
fn public_members(members: &serde_json::Value) -> bool {
	members == "all"
		|| members.as_array().is_some_and(|entries| {
			entries.iter().all(|entry| {
				entry.is_string()
					|| entry.as_object().is_some_and(|rule| {
						rule.iter().all(|(field, value)| {
							matches!(field.as_str(), "kind" | "project" | "harness") && value.is_string()
						})
					})
			})
		})
}
// A diagnostics or operator link can read the proposal as JSON. A new host-only setting must
// not silently become part of an existing directory contract.
fn public_target(target: &serde_json::Value) -> bool {
	use serde_json::Value;
	let only = |row: &Value, names: &[&str]| {
		row.as_object()
			.is_some_and(|fields| fields.keys().all(|key| names.contains(&key.as_str())))
	};
	target.is_null()
		|| only(target, &["owner", "operations", "rooms", "bots"])
			&& target.get("operations").is_none_or(|ops| {
				ops.as_array()
					.is_some_and(|rows| rows.iter().all(|op| only(op, &["session", "capability"])))
			})
			&& target.get("rooms").is_none_or(|rooms| {
				rooms.as_array().is_some_and(|rows| {
					rows.iter().all(|room| {
						only(room, &["name", "manager", "policy", "members", "admit"])
							&& room.get("members").is_none_or(public_members)
					})
				})
			})
			&& target.get("bots").is_none_or(|bots| {
				bots.as_object().is_some_and(|rows| {
					rows.values().all(|bot| {
						only(
							bot,
							&[
								"state",
								"nickname",
								"harness",
								"permission",
								"project",
								"model",
								"effort",
								"operators",
							],
						)
					})
				})
			})
}

/// New host fields stay private until the review contract includes them.
pub fn is_review(view: &serde_json::Value) -> bool {
	view["format"] == REVIEW_FORMAT
		&& public_target(&view["target"])
		&& view.as_object().is_some_and(|fields| {
			fields.keys().all(|key| {
				matches!(
					key.as_str(),
					"format"
						| "revision"
						| "generation"
						| "target"
						| "ok"
						| "converged"
						| "summary"
						| "failure"
						| "conditions"
						| "offers"
						| "active"
						| "updated"
						| "receipts"
						| "reset"
						| "rebuilding"
				)
			})
		})
}

impl Request {
	/// The directory and the host both check the same published offer.
	pub fn allowed(&self, view: &serde_json::Value) -> bool {
		is_review(view)
			&& view["revision"] == self.revision
			&& match &self.work {
				Action::Withdraw {} => {
					view["active"]["request"].is_string()
						&& view["active"]["node"].is_string()
						&& view["offers"].as_object().is_some_and(|offers| offers.is_empty())
				}
				Action::Approve { node } => {
					view["target"].is_object()
						&& view.get("active").is_some_and(serde_json::Value::is_null)
						&& view["offers"][node] == true
				}
			}
	}
	pub fn parse(input: &str) -> Option<Self> {
		if input.len() > MAX_REQUEST {
			return None;
		}
		let request: Self = serde_json::from_str(input).ok()?;
		if request.revision.len() != 32
			|| !request
				.revision
				.bytes()
				.all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
		{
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
	fn host_fields_cannot_travel_inside_a_review() {
		use serde_json::json;
		let mut view = json!({"format":REVIEW_FORMAT,"target":{"bots":{"desk":{"state":"running"}},"rooms":[{"name":"a"}],"operations":[{"session":"desk"}]}});
		assert!(is_review(&view));
		view["target"]["rooms"][0]["members"] = json!([{"kind":"bot","project":"notes"}]);
		assert!(is_review(&view));
		view["target"]["rooms"][0]["members"][0]["private"] = json!("secret");
		assert!(!is_review(&view));
		view["target"]["rooms"][0]["members"] = json!([]);
		for path in [
			"/target",
			"/target/bots/desk",
			"/target/rooms/0",
			"/target/operations/0",
		] {
			view.pointer_mut(path).unwrap()["private"] = json!("secret");
			assert!(!is_review(&view));
			view.pointer_mut(path)
				.unwrap()
				.as_object_mut()
				.unwrap()
				.remove("private");
		}
	}
	#[test]
	fn requests_cannot_supply_deployment_inputs() {
		let revision = "a".repeat(32);
		for work in [
			serde_json::json!({"action":"delete"}),
			serde_json::json!({"action":"withdraw","node":"owner"}),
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
