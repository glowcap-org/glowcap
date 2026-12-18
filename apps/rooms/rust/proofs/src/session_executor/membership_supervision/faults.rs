//! Interrupt the upstream subscription or pause execution after admission.
use super::*;

/// A validated upstream refusal happens before the subscription effect. The
/// same membership worker must obtain a new receipt after its finite wait.
pub(super) struct RefuseFirstSubscription {
	pub(super) inner: Box<dyn Content>,
	pub(super) attempts: Rc<Cell<usize>>,
}
impl Content for RefuseFirstSubscription {
	fn dependent_requirement(&self, input: Invocation<'_>) -> Result<Requirement> {
		self.inner.dependent_requirement(input)
	}
	fn requirement(&self, input: Invocation<'_>) -> Result<Requirement> {
		self.inner.requirement(input)
	}
	fn references(&self, input: Invocation<'_>) -> Result<Vec<loam::ReferenceRequest>> {
		self.inner.references(input)
	}
	fn invoke(&self, call: &mut Call<'_>, input: Invocation<'_>) -> Result<Argument> {
		if input.verb == "subscribe" {
			let previous = self.attempts.get();
			self.attempts.set(previous + 1);
			if previous == 0 {
				return Err(loam::refusal("rate-limited: retry-after-ms=1; scope=room-join"));
			}
		}
		self.inner.invoke(call, input)
	}
}

pub(super) struct HoldExecution {
	pub(super) inner: Box<dyn Content>,
	pub(super) platform: Platform,
	pub(super) admitted: Rc<Cell<bool>>,
}
impl Content for HoldExecution {
	fn dependent_requirement(&self, input: Invocation<'_>) -> Result<Requirement> {
		self.inner.dependent_requirement(input)
	}
	fn requirement(&self, input: Invocation<'_>) -> Result<Requirement> {
		self.inner.requirement(input)
	}
	fn references(&self, input: Invocation<'_>) -> Result<Vec<loam::ReferenceRequest>> {
		self.inner.references(input)
	}
	fn invoke(&self, call: &mut Call<'_>, input: Invocation<'_>) -> Result<Argument> {
		let reply = self.inner.invoke(call, input)?;
		if input.verb == "command" {
			self.platform.suspended.set(true);
			self.admitted.set(true);
		}
		Ok(reply)
	}
}
