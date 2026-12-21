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

pub(super) struct Run<'a> {
	events: Vec<Value>,
	target: Value,
	pub(super) controller: &'a mut controller::Controller,
	pub(super) failed: bool,
	pub(super) dirty: bool,
}
impl<'a> Run<'a> {
	pub(super) fn new(controller: &'a mut controller::Controller) -> Self {
		Self {
			controller,
			target: Value::Null,
			events: vec![],
			failed: false,
			dirty: false,
		}
	}
	pub(super) fn target(&mut self, source: &Path, cfg: &Baseline) -> Result<inputs::Inputs> {
		self.target = serde_json::to_value(cfg)?;
		self.controller.inputs(source, cfg)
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
		if let Err(e) = self.controller.execution.boundary(&self.controller.revision, target) {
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
		self.controller.reviewed(node, &self.events)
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
		self.events
			.push(json!({"phase":phase,"target":target,"status":status,"message":message}));
		if self.controller.tracks_progress(phase, status) {
			let mut view =
				json!({"target":self.target,"steps":self.events,"summary":"Checking deployment","converged":false});
			if self.controller.publish(&mut view, false).is_err() {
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

		let mut view = json!({"target":self.target,"ok":!self.failed,"converged":!self.failed&&(!self.dirty||apply),"summary":summary,"steps":self.events});
		self.controller.publish(
			&mut view,
			!apply
				&& !self.target.is_null()
				&& !self
					.events
					.iter()
					.any(|e| e["target"] == "deployment" && e["status"] == "blocked"),
		)?;
		Ok(view)
	}
}

pub(super) fn print(report: &Value) {
	if let Some(steps) = report["steps"].as_array() {
		for step in steps {
			let field = |key: &str| step[key].as_str().unwrap_or_default();
			eprintln!("{:>11}  {}  {}", field("status"), field("target"), field("message"));
		}
	}
	if let Some(summary) = report["summary"].as_str() {
		eprintln!("{summary}");
	}
}
