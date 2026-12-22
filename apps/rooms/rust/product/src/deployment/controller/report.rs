//! One condition per resource, replaced on observation. A pending action
//! has a private identity. Only its human description enters a report.
mod rows;
use super::{Baseline, Observation, Result, Step, schedule};
use crate::deployment::Fault;
use crate::deployment::baseline::SHARED;
use serde_json::{Value, json};
use std::collections::BTreeMap;
/// The longest cause a condition shows.
const MAX_SHOWN: usize = 320;
#[derive(Default, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, serde::Serialize)]
#[serde(rename_all = "lowercase")]
enum State {
	#[default]
	Current,
	Pending,
	Unchecked,
	Working,
	Skipped,
	Failed,
	Unknown,
}
#[derive(serde::Serialize)]
struct Condition {
	status: State,
	messages: Vec<String>,
}
pub enum Publication<'a> {
	Review,
	Detail,
	Active { request: &'a str, node: &'a str },
	Closed,
}

#[derive(Default)]
pub struct Report {
	target: Value,
	pub(super) dependencies: schedule::Dependencies,
	generation: Option<String>,
	conditions: BTreeMap<Step, Condition>,
	pub failed: bool,
}
impl Report {
	pub fn target(&mut self, cfg: &Baseline, dependencies: schedule::Dependencies) -> Result<&str> {
		self.target = serde_json::to_value(cfg)?;
		self.dependencies = dependencies;
		Ok(self.generation.insert(cfg.generation()?))
	}
	pub fn observe(&mut self, key: &Step, obs: &Observation) {
		let status = if obs.changes.is_empty() {
			State::Current
		} else {
			State::Pending
		};
		let mut messages = Vec::with_capacity(obs.changes.len());
		for change in &obs.changes {
			change.describe(&mut messages);
		}
		self.conditions.insert(key.clone(), Condition { status, messages });
	}
	fn stop(&mut self, key: &Step, status: State, message: String) {
		self.failed = true;
		self.conditions.insert(
			key.clone(),
			Condition {
				status,
				messages: vec![message],
			},
		);
	}
	pub fn skip(&mut self, key: &Step, prerequisite: &Step) {
		self.stop(key, State::Skipped, format!("Requires {prerequisite}"));
	}
	pub fn block(&mut self, key: &Step, reason: String) {
		self.stop(key, State::Failed, reason);
	}
	/// Record why `key` stopped. The page shows a sentence this module wrote.
	/// Any other cause goes to the controller's output, which the page names.
	pub fn fail(&mut self, uncertain: bool, key: &Step, error: &Fault, action: &str) {
		let fits = |sentence: &&str| sentence.len() <= MAX_SHOWN && !sentence.chars().any(char::is_control);
		let safe = error.shown().filter(fits).unwrap_or_else(|| {
			eprintln!("{key}: {error}");
			"Request refused. The deployment controller's output has the cause"
		});
		let status = if uncertain { State::Unknown } else { State::Failed };
		self.stop(key, status, format!("{}. {action}", safe.trim_end_matches('.')));
	}
	pub fn working(&mut self, key: &Step) -> Result<()> {
		self.conditions.get_mut(key).ok_or("missing observation")?.status = State::Working;
		Ok(())
	}
	pub fn converged(&self) -> bool {
		!self.failed && self.conditions.values().all(|c| c.status == State::Current)
	}
	pub fn view(&self, revision: &str, publication: Publication<'_>) -> Value {
		let active = match publication {
			Publication::Active { request, node } => json!({"request":request,"node":node}),
			_ => Value::Null,
		};
		let review = matches!(publication, Publication::Review) && !self.conditions.contains_key(&Step::Deployment);
		let (conditions, offers) = if matches!(publication, Publication::Detail) {
			(json!(self.conditions), json!({}))
		} else {
			self.rows(review)
		};
		let done = active.is_null();
		let current = done && self.converged();
		let summary = if !done && !self.conditions.values().any(|c| c.status == State::Working) {
			"Checking the approved repair against the live deployment."
		} else if !done {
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
		let mut view = json!({
			"revision":revision, "generation":self.generation, "target":self.target,
			"ok":!self.failed, "converged":current, "summary":summary, "failure":failure,
		});
		view["conditions"] = conditions;
		view["offers"] = offers;
		view["active"] = active;
		view
	}
}

#[cfg(test)]
mod tests;
