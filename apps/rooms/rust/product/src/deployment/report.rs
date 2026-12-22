//! One condition per resource, replaced on observation. A pending action
//! has a private identity. Only its human description enters a report.
use super::*;
use controller::{Caller, Controller, Offer};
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
pub(super) struct Run<'a> {
	pub caller: Caller<'a>,
	controller: &'a Controller,
	pub offer: Offer,
	target: Value,
	dependencies: resources::Dependencies,
	generation: Option<String>,
	conditions: BTreeMap<String, Condition>,
	pub failed: bool,
}
impl<'a> Run<'a> {
	pub fn new(controller: &'a Controller, caller: Caller<'a>) -> Result<Self> {
		Ok(Self {
			caller,
			controller,
			offer: Offer {
				revision: operation()?,
				..Offer::default()
			},
			target: Value::Null,
			dependencies: BTreeMap::new(),
			generation: None,
			conditions: BTreeMap::new(),
			failed: false,
		})
	}
	pub fn target(
		&mut self,
		root: &Path,
		cfg: &Baseline,
		dependencies: resources::Dependencies,
	) -> Result<inputs::Inputs> {
		let generation = self.generation.insert(cfg.generation()?);
		self.target = serde_json::to_value(cfg)?;
		self.dependencies = dependencies;
		let inputs = inputs::Inputs::capture(
			root,
			cfg,
			generation,
			&self.controller.binary,
			matches!(self.caller, Caller::Reset(_)),
		)?;
		if let Caller::Operator { before, .. } = self.caller
			&& before.version != inputs.version
		{
			return Err("deployment inputs changed since review".into());
		}
		if matches!(self.caller, Caller::Observe | Caller::Host { .. }) {
			self.offer.grants = admission::declarations(cfg, generation);
		}
		self.offer.version = inputs.version;
		Ok(inputs)
	}
	pub fn observe(&mut self, key: &str, obs: Observation) {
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
		self.offer.actions.insert(key.into(), obs);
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
	pub fn before(&mut self, key: &str) -> Result<()> {
		if let Caller::Operator { .. } = self.caller {
			self.conditions.get_mut(key).ok_or("missing observation")?.status = State::Working;
			let mut view = self.view(false);
			self.controller.publish(&mut view)?;
			self.controller.boundary(&self.offer.revision)?;
		}
		Ok(())
	}
	pub fn converged(&self) -> bool {
		!self.failed && self.conditions.values().all(|c| c.status == State::Current)
	}
	fn view(&self, done: bool) -> Value {
		let current = done && self.converged();
		let accepting = done
			&& matches!(self.caller, Caller::Observe)
			&& !self.target.is_null()
			&& !self.conditions.contains_key("deployment");
		let summary = if !done {
			"Applying approved changes."
		} else if self.failed {
			"Incomplete. Check the affected resources."
		} else if current {
			"Verified. No remaining changes."
		} else {
			"Review pending changes before applying."
		};
		let offers = if accepting {
			actions::offers(&self.offer.actions, &self.dependencies)
		} else {
			json!({})
		};
		let failure = self
			.conditions
			.values()
			.find(|c| matches!(c.status, State::Failed | State::Unknown))
			.and_then(|c| c.messages.first());
		json!({"revision":self.offer.revision,"target":self.target,"generation":self.generation,"dependencies":self.dependencies,"conditions":self.conditions,"ok":!self.failed,"converged":current,"summary":summary,"failure":failure,"offers":offers,"accepting":accepting,"withdraw":!done})
	}
	pub fn finish(self, root: &Path) -> Result<(Value, Offer)> {
		let mut report = self.view(true);
		if matches!(self.caller, Caller::Host { .. }) {
			report["admissionDirectories"] = admission::paths(root, &self.offer.grants)?
		}
		Ok((report, self.offer))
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
