//! A single writer owns each reconciliation key. Persist transitions before
//! dispatching work. A checkpoint identifies what to observe after failure,
//! never permission to repeat it. Effect receipts belong to the resource.
pub mod registry;
use serde::{Deserialize, Serialize};

#[derive(Clone, Copy, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum State {
	Running,
	Interrupted,
	Paused,
	Cancelled,
	Blocked,
	Verified,
}
impl State {
	pub fn waiting(self) -> bool {
		matches!(self, Self::Paused | Self::Interrupted | Self::Blocked)
	}
}

#[derive(Clone, Debug, Deserialize, Serialize)]
pub struct Execution<S> {
	pub id: String,
	pub request: String,
	pub node: S,
	pub state: State,
	pub updated: u64,
	pub pending: Option<String>,
	pub completed: Vec<String>,
}

#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct Journal<S = String> {
	pub current: Option<Execution<S>>,
	version: String,
	pub history: Vec<Execution<S>>,
}

impl<S> Default for Journal<S> {
	fn default() -> Self {
		Self {
			current: None,
			version: String::new(),
			history: vec![],
		}
	}
}
impl<S> Journal<S> {
	pub fn recover(&mut self, now: u64) -> bool {
		if let Some(run) = &mut self.current
			&& run.state == State::Running
		{
			run.state = State::Interrupted;
			run.updated = now;
			return true;
		}
		false
	}

	pub fn start(&mut self, request: String, node: S, version: String, now: u64) -> Result<(), &'static str> {
		if let Some(run) = &self.current
			&& (run.state == State::Running || run.state.waiting())
		{
			return Err("finish or cancel the previous repair first");
		}
		if let Some(mut previous) = self.current.take() {
			previous.completed.clear();
			self.history.insert(0, previous);
			self.history.truncate(8);
		}
		self.version = version;
		self.current = Some(Execution {
			id: request.clone(),
			request,
			node,
			state: State::Running,
			updated: now,
			pending: None,
			completed: Vec::new(),
		});
		Ok(())
	}

	pub fn resumable(&self, version: &str) -> bool {
		self.version == version && self.current.as_ref().is_some_and(|run| run.state.waiting())
	}

	pub fn resume(&mut self, request: String, version: &str, now: u64) -> Result<(), &'static str> {
		if !self.resumable(version) {
			return Err("repair inputs changed or repair is not waiting");
		}
		let run = self.current.as_mut().ok_or("no repair")?;
		run.request = request;
		run.updated = now;
		run.state = State::Running;
		Ok(())
	}

	pub fn checkpoint(&mut self, resource: &str, now: u64) -> Result<(), &'static str> {
		let run = self.current.as_mut().ok_or("no repair")?;
		if run.state != State::Running {
			return Err("repair stopped");
		}
		run.pending = Some(resource.to_owned());
		run.completed.retain(|key| key != resource);
		run.updated = now;
		Ok(())
	}

	pub fn acknowledge(&mut self, now: u64) -> Result<(), &'static str> {
		let run = self.current.as_mut().ok_or("no repair")?;
		if run.state != State::Running {
			return Err("repair stopped");
		}
		if let Some(resource) = run.pending.take() {
			run.completed.push(resource);
		}
		run.updated = now;
		Ok(())
	}

	pub fn stop(&mut self, state: State, now: u64) -> Result<(), &'static str> {
		let run = self.current.as_mut().ok_or("no repair")?;
		if !matches!(
			state,
			State::Paused | State::Blocked | State::Verified | State::Cancelled
		) || !(run.state == State::Running || state == State::Cancelled && run.state.waiting())
		{
			return Err("invalid repair transition");
		}
		if state == State::Verified
			&& let Some(resource) = run.pending.take()
		{
			run.completed.push(resource);
		}
		run.state = state;
		run.updated = now;
		Ok(())
	}
}

#[cfg(test)]
mod tests {
	use super::*;

	#[test]
	fn crash_before_ack_requires_new_approval_and_same_inputs() {
		let mut log: Journal = Journal::default();
		log.start("a".into(), "group".into(), "v1".into(), 1).unwrap();
		log.checkpoint("one", 2).unwrap();
		log.acknowledge(3).unwrap();
		log.checkpoint("two", 4).unwrap();
		let mut restored: Journal = serde_json::from_slice(&serde_json::to_vec(&log).unwrap()).unwrap();
		assert!(restored.recover(5));
		assert!(!restored.recover(6));
		assert!(restored.checkpoint("three", 7).is_err());
		assert!(restored.resume("b".into(), "v2", 8).is_err());
		restored.resume("c".into(), "v1", 9).unwrap();
		let run = restored.current.as_ref().unwrap();
		assert_eq!(run.id, "a");
		assert_eq!(run.request, "c");
		assert_eq!(run.pending.as_deref(), Some("two"));
		assert_eq!(run.completed, ["one"]);
		restored.stop(State::Paused, 10).unwrap();
		assert!(restored.checkpoint("three", 11).is_err());
		restored.stop(State::Cancelled, 12).unwrap();
		assert!(restored.resume("d".into(), "v1", 13).is_err());
		restored.start("e".into(), "group".into(), "v2".into(), 14).unwrap();
		assert_eq!(restored.history[0].state, State::Cancelled);
	}
}
