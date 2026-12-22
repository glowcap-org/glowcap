//! One condition per resource, replaced on observation. A pending action
//! has a private identity. Only its human description enters a report.
use super::{Baseline, Change, Fault, Observation, Result, actions, resources};
use serde_json::{Value, json};
use std::collections::BTreeMap;
/// The longest cause a condition shows.
const MAX_SHOWN: usize = 320;
#[derive(Clone, Copy, PartialEq, Eq, serde::Serialize)]
#[serde(rename_all = "lowercase")]
enum State {
	Current,
	Pending,
	Failed,
	Unknown,
	Working,
}
#[derive(serde::Serialize)]
struct Condition {
	status: State,
	messages: Vec<String>,
}
pub(super) enum Publication<'a> {
	Review(&'a actions::Plan),
	Applying { request: &'a str, node: &'a str },
	Closed,
}

#[derive(Default)]
pub(super) struct Report {
	target: Value,
	dependencies: resources::Dependencies,
	generation: Option<String>,
	conditions: BTreeMap<String, Condition>,
	pub failed: bool,
}
impl Report {
	pub fn target(&mut self, cfg: &Baseline, dependencies: resources::Dependencies) -> Result<&str> {
		self.target = serde_json::to_value(cfg)?;
		self.dependencies = dependencies;
		Ok(self.generation.insert(cfg.generation()?))
	}
	pub fn observe(&mut self, key: &str, obs: &Observation) {
		let status = if obs.changes.is_empty() {
			State::Current
		} else {
			State::Pending
		};
		self.conditions.insert(
			key.into(),
			Condition {
				status,
				messages: obs.changes.iter().map(Change::message).collect(),
			},
		);
	}
	pub fn block(&mut self, key: &str, reason: String) {
		self.failed = true;
		self.conditions.insert(
			key.into(),
			Condition {
				status: State::Failed,
				messages: vec![reason],
			},
		);
	}
	/// Record why `key` stopped. The page shows a sentence this module wrote.
	/// Any other cause goes to the controller's output, which the page names.
	pub fn fail(&mut self, uncertain: bool, key: &str, error: &Fault, action: &str) {
		self.failed = true;
		let fits = |sentence: &&str| sentence.len() <= MAX_SHOWN && !sentence.chars().any(char::is_control);
		let safe = error.shown().filter(fits).unwrap_or_else(|| {
			eprintln!("{key}: {error}");
			"Request refused. The deployment controller's output has the cause"
		});
		self.conditions.insert(
			key.into(),
			Condition {
				status: if uncertain { State::Unknown } else { State::Failed },
				messages: vec![format!("{}. {action}", safe.trim_end_matches('.'))],
			},
		);
	}
	pub fn working(&mut self, key: &str) -> Result<()> {
		self.conditions.get_mut(key).ok_or("missing observation")?.status = State::Working;
		Ok(())
	}
	pub fn converged(&self) -> bool {
		!self.failed && self.conditions.values().all(|c| c.status == State::Current)
	}
	pub fn view(&self, revision: &str, publication: Publication<'_>) -> Value {
		let (offers, active) = match publication {
			Publication::Review(plan) if !self.target.is_null() && !self.conditions.contains_key("deployment") => {
				(actions::offers(plan, &self.dependencies), Value::Null)
			}
			Publication::Applying { request, node } => (json!({}), json!({"request":request,"node":node})),
			Publication::Closed | Publication::Review(_) => (json!({}), Value::Null),
		};
		let done = active.is_null();
		let current = done && self.converged();
		let summary = if !done {
			"Applying approved changes."
		} else if self.failed {
			"Incomplete. Check the affected resources."
		} else if current {
			"Verified. No remaining changes."
		} else {
			"Review pending changes before applying."
		};
		let failure = self
			.conditions
			.values()
			.find(|c| matches!(c.status, State::Failed | State::Unknown))
			.and_then(|c| c.messages.first());
		json!({
			"revision":revision, "generation":self.generation, "target":self.target,
			"dependencies":self.dependencies, "conditions":self.conditions,
			"offers":offers, "active":active,
			"ok":!self.failed, "converged":current, "summary":summary, "failure":failure,
		})
	}
}
pub(super) fn print(report: &Value) {
	if let Some(conditions) = report["conditions"].as_object() {
		for (key, c) in conditions {
			let state = c["status"].as_str().unwrap_or_default();
			let messages = c["messages"]
				.as_array()
				.into_iter()
				.flatten()
				.filter_map(Value::as_str)
				.collect::<Vec<_>>()
				.join(". ");
			eprintln!("{state:>10}  {key}  {messages}");
		}
	}
	if let Some(summary) = report["summary"].as_str() {
		eprintln!("{summary}")
	}
}
