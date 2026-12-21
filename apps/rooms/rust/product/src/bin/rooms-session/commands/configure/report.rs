//! One event stream for the terminal and the machine-readable final report.
//! Only verification can label the deployment converged.
use super::*;

#[derive(Clone, Copy, PartialEq, Eq, serde::Serialize)]
#[serde(rename_all = "lowercase")]
pub(super) enum Phase {
	Plan,
	Apply,
	Verify,
}

pub(super) struct Report<'a> {
	events: Vec<Value>,
	target: Value,
	publication: Option<&'a mut controller::Publication>,
	pub(super) failed: bool,
	pub(super) dirty: bool,
	pub(super) json: bool,
}
impl<'a> Report<'a> {
	pub(super) fn new(json: bool, publication: Option<&'a mut controller::Publication>) -> Self {
		Self {
			json,
			publication,
			target: Value::Null,
			events: vec![],
			failed: false,
			dirty: false,
		}
	}
	pub(super) fn target(&mut self, source: &Path, cfg: &Baseline) -> Result<inputs::Inputs> {
		self.target = serde_json::to_value(cfg)?;
		if let Some(p) = &mut self.publication {
			return p.inputs(source, cfg);
		}
		inputs::Inputs::capture(source, cfg, &[0; 32])
	}
	pub(super) fn planned(&self, name: &str) -> bool {
		self.events
			.iter()
			.any(|e| e["target"] == name && e["status"] == "planned")
	}
	pub(super) fn boundary(&mut self, target: Option<&str>) -> bool {
		if self.failed {
			return false;
		}
		if let Some(p) = &mut self.publication
			&& let Err(e) = p.execution.boundary(&p.revision, target)
		{
			self.fail(
				Phase::Apply,
				"deployment",
				e.as_ref(),
				"Check the repair status before continuing.",
			);
			return false;
		}
		true
	}
	pub(super) fn reviewed(&self, node: &str) -> bool {
		self.publication.as_ref().is_none_or(|p| p.reviewed(node, &self.events))
	}
	pub(super) fn record(&mut self, phase: Phase, name: &str, changes: Vec<String>) {
		if changes.is_empty() {
			self.event(phase, name, "current", "");
		} else {
			for change in changes {
				self.change(phase, name, &change);
			}
		}
	}
	pub(super) fn event(&mut self, phase: Phase, target: &str, status: &str, message: &str) {
		if !self.json {
			eprintln!("{status:>11}  {target}  {message}");
		}
		self.events
			.push(json!({"phase":phase,"target":target,"status":status,"message":message}));
		if let Some(p) = &self.publication {
			let mut view =
				json!({"target":self.target,"steps":self.events,"summary":"Checking deployment","converged":false});
			if p.publish(&mut view, false).is_err() {
				self.failed = true;
			}
		}
	}
	pub(super) fn change(&mut self, phase: Phase, target: &str, what: &str) {
		let status = match phase {
			Phase::Plan => {
				self.dirty = true;
				"planned"
			}
			Phase::Apply => "applied",
			Phase::Verify => {
				self.failed = true;
				"drift"
			}
		};
		self.event(phase, target, status, what)
	}
	pub(super) fn fail(&mut self, phase: Phase, target: &str, error: &dyn std::error::Error, action: &str) {
		self.failed = true;
		let detail = error.to_string();
		// Refusals can include remote strings or command input. Do not publish
		// bearer material, terminal escapes, or arbitrary process output.
		let safe = if detail.contains("ocapn:")
			|| detail.contains("~")
			|| detail.len() > 320
			|| detail.chars().any(char::is_control)
		{
			"Request refused. Inspect private service diagnostics."
		} else {
			&detail
		};
		let status = if phase == Phase::Apply {
			"unconfirmed"
		} else {
			"blocked"
		};
		self.event(
			phase,
			target,
			status,
			&format!("{}. {action}", safe.trim_end_matches('.')),
		);
	}
	pub(super) fn finish(&self, apply: bool) -> Result<Value> {
		let summary = if self.failed {
			"Incomplete. Check the reported targets and run a new plan before applying again."
		} else if self.dirty && !apply {
			"Changes pending. Review grants and restarts before using --apply."
		} else {
			"Verified. No remaining changes."
		};
		if !self.json {
			eprintln!("{summary}");
		}
		let mut view = json!({"target":self.target,"ok":!self.failed,"converged":!self.failed&&(!self.dirty||apply),"summary":summary,"steps":self.events});
		if let Some(p) = &self.publication {
			p.publish(
				&mut view,
				!apply
					&& !self.target.is_null()
					&& !self
						.events
						.iter()
						.any(|e| e["target"] == "deployment" && e["status"] == "blocked"),
			)?;
		}
		Ok(view)
	}
}
