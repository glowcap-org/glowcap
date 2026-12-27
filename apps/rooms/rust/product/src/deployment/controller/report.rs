//! One condition per resource, replaced on observation. A pending action
//! has a private identity. Only its human description enters a report.
mod rows;
use super::{Baseline, Observation, Result, Step, schedule};
use crate::deployment::Fault;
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
	Waiting,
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
impl Condition {
	fn failed(&self) -> bool {
		matches!(self.status, State::Skipped | State::Failed | State::Unknown)
	}
}
pub enum Publication<'a> {
	Review,
	Host { detail: bool },
	Active { request: &'a str, node: &'a str },
	Closed,
}

#[derive(Default)]
pub struct Report {
	pub(super) managed: super::host::Managed,
	target: Value,
	pub(super) dependencies: schedule::Dependencies,
	generation: Option<String>,
	conditions: BTreeMap<Step, Condition>,
}
impl Report {
	pub fn target(&mut self, cfg: &Baseline, dependencies: schedule::Dependencies) -> Result<&str> {
		self.target = serde_json::to_value(cfg)?;
		self.dependencies = dependencies;
		Ok(self.generation.insert(cfg.generation()?))
	}
	pub fn observe(&mut self, key: &Step, obs: &Observation) {
		let mut messages = Vec::new();
		let status = if let Some(change) = obs.change() {
			change.describe(&mut messages);
			State::Pending
		} else {
			State::Current
		};
		self.conditions.insert(key.clone(), Condition { status, messages });
	}
	fn stop(&mut self, key: &Step, status: State, message: String) {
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
	pub fn confirmed_absent(&self) -> impl Iterator<Item = &std::sync::Arc<str>> {
		self.conditions.iter().filter_map(|(step, condition)| match step {
			Step::Remove(name) if condition.status == State::Current => Some(name),
			_ => None,
		})
	}
	pub fn pending_removal(&mut self, name: std::sync::Arc<str>, messages: Vec<String>) {
		self.conditions.insert(
			Step::Remove(name),
			Condition {
				status: State::Pending,
				messages,
			},
		);
	}
	pub fn failed(&self) -> bool {
		self.conditions.values().any(Condition::failed)
	}
	pub fn removal(&mut self, name: std::sync::Arc<str>, status: Result<()>) {
		match status {
			Ok(()) => self.observe(&Step::Remove(name), &Observation::new(None, None)),
			Err(reason) => {
				let action = format!(
					"The host administrator can check the session with configure --release {name} and storage with configure --remove {name}."
				);
				self.fail(false, &Step::Remove(name), &reason, &action);
			}
		}
	}
	// A required host confirmation cannot veto a repair to another resource.
	pub fn blocks_execution(&self) -> bool {
		self.conditions
			.iter()
			.any(|(key, c)| !matches!(key, Step::Remove(_)) && c.failed())
	}
	pub fn absent_managed(&self) -> impl Iterator<Item = &std::sync::Arc<str>> {
		self.confirmed_absent().filter(|name| self.managed.owns(name))
	}
	/// Whether only bot stops and removals remain, which no operator can approve.
	fn only_host_work(&self) -> bool {
		self.conditions
			.iter()
			.all(|(step, c)| c.status == State::Current || matches!(step, Step::Stop(_) | Step::Remove(_)))
	}
	/// Whether the check or change itself stopped and no resource is in trouble.
	fn only_the_run_failed(&self) -> bool {
		let mut failed = self.conditions.iter().filter(|(_, c)| c.failed());
		matches!((failed.next(), failed.next()), (Some((Step::Deployment, _)), None))
	}
	fn pending(&self) -> bool {
		self.conditions.values().any(|c| c.status == State::Pending)
	}
	pub fn converged(&self) -> bool {
		self.conditions.values().all(|c| c.status == State::Current) && self.absent_managed().next().is_none()
	}
	pub fn view(&self, revision: &str, publication: Publication<'_>) -> Value {
		let active = match publication {
			Publication::Active { request, node } => json!({"request":request,"node":node}),
			_ => Value::Null,
		};
		let review = matches!(publication, Publication::Review) && !self.conditions.contains_key(&Step::Deployment);
		let format = match publication {
			Publication::Host { .. } => "rooms.plan.v1",
			Publication::Review | Publication::Active { .. } | Publication::Closed => super::REVIEW_FORMAT,
		};
		let (mut conditions, offers) = if matches!(publication, Publication::Host { detail: true }) {
			(json!(self.conditions), json!({}))
		} else {
			self.rows(review)
		};
		let done = active.is_null();
		let current = done && self.converged();
		let failed = self.failed();
		let summary = if !done && !self.conditions.values().any(|c| c.status == State::Working) {
			"Checking the approved repair against the live deployment."
		} else if !done {
			"Applying approved changes."
		} else if self.only_the_run_failed() {
			"The last check or change did not finish."
		} else if failed {
			"Some resources need attention."
		} else if current {
			"Everything checked matches the saved configuration."
		} else if self.only_host_work() {
			if self.pending() {
				"Changes are waiting for the host administrator."
			} else {
				"The host administrator can apply the plan to clear the records of removed bots."
			}
		} else {
			"Changes are waiting for approval."
		};
		let failure = self
			.conditions
			.values()
			.find(|c| matches!(c.status, State::Failed | State::Unknown))
			.and_then(|c| c.messages.first());
		let mut view = json!({
			"format":format, "revision":revision, "generation":self.generation, "target":self.target,
			"ok":!failed, "converged":current, "summary":summary, "failure":failure,
		});
		if let Some(rows) = conditions.as_object_mut() {
			for (key, row) in rows {
				if let Some(("bot" | "stop" | "remove", name)) = key.split_once('/') {
					row["managed"] = json!(self.managed.owns(name));
				}
			}
		}
		view["conditions"] = conditions;
		view["offers"] = offers;
		view["active"] = active;
		view
	}
}

#[cfg(test)]
mod tests;
