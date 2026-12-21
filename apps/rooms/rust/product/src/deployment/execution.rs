//! Only the host controller writes this record, under the console lock.
//! The read-only view never contains an approval fingerprint or a capability.
use super::*;
use crate::reconcile::State;
type Journal = crate::reconcile::Journal<Scope>;

/// The host can include prerequisites, select another source and retire
/// members. A public review can only authorize a node of the saved plan.
#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize, Deserialize)]
#[serde(untagged)]
pub(super) enum Scope {
	Operator(String),
	Host {
		node: Option<String>,
		source: Option<PathBuf>,
	},
}

use rooms_application::server::operations::operator::deployment::{Action, Request};
use std::{path::PathBuf, time::SystemTime};

pub(super) fn now() -> Result<u64> {
	Ok(SystemTime::now()
		.duration_since(SystemTime::UNIX_EPOCH)?
		.as_millis()
		.try_into()?)
}
pub(super) struct Execution {
	path: PathBuf,
	pub journal: Journal,
	// True only within this process, after a checkpoint for this attempt.
	dispatched: bool,
	#[cfg(unix)]
	pub socket: std::os::unix::net::UnixDatagram,
}
impl Execution {
	#[cfg(unix)]
	pub fn open(path: PathBuf, socket: std::os::unix::net::UnixDatagram) -> Result<Self> {
		let mut journal: Journal = rooms_platform::storage::read(&path, 128 * 1024)?
			.map(|bytes| serde_json::from_slice(&bytes))
			.transpose()?
			.unwrap_or_default();
		if journal.recover(now()?) {
			host::write(&path, &serde_json::to_vec(&journal)?)?;
		}
		Ok(Self {
			path,
			journal,
			socket,
			dispatched: false,
		})
	}
	pub fn update(
		&mut self,
		change: impl FnOnce(&mut Journal, u64) -> std::result::Result<(), &'static str>,
	) -> Result<()> {
		let mut next = self.journal.clone();
		change(&mut next, now()?)?;
		host::write(&self.path, &serde_json::to_vec(&next)?)?;
		self.journal = next;
		if !self.running() {
			self.dispatched = false;
		}
		Ok(())
	}
	pub fn host_owned(&self) -> bool {
		self.journal
			.current
			.as_ref()
			.is_some_and(|run| matches!(run.node, Scope::Host { .. }))
	}
	pub fn running(&self) -> bool {
		self.journal
			.current
			.as_ref()
			.is_some_and(|run| run.state == State::Running)
	}
	pub fn boundary(&mut self, revision: &str, target: Option<&str>) -> Result<()> {
		#[cfg(unix)]
		for _ in 0..32 {
			let mut bytes = [0; 1025];
			let n = match self.socket.recv(&mut bytes) {
				Ok(n) => n,
				Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => break,
				Err(e) => return Err(e.into()),
			};
			if let Some(req) = std::str::from_utf8(&bytes[..n]).ok().and_then(Request::parse)
				&& !self.host_owned()
				&& req.revision == revision
			{
				let state = match req.work {
					Action::Pause => State::Paused,
					Action::Cancel => State::Cancelled,
					_ => continue,
				};
				let completed = self.dispatched;
				self.update(|j, t| {
					if completed {
						j.acknowledge(t)?;
					}
					j.stop(state, t)
				})?;
				return Err("repair stopped at a resource boundary".into());
			}
		}
		if let Some(name) = target {
			let completed = self.dispatched;
			self.update(|j, t| {
				if completed {
					j.acknowledge(t)?;
				}
				j.checkpoint(name, t)
			})?;
			self.dispatched = true;
		}
		Ok(())
	}
}

#[cfg(all(unix, test))]
mod tests {
	use super::*;
	use std::{fs, os::unix::net::UnixDatagram};

	#[test]
	fn recovery_and_controls_use_the_durable_boundary() -> Result<()> {
		let root = std::env::temp_dir().join(format!("rooms-{}", operation().unwrap()));
		fs::create_dir(&root)?;
		let path = root.join("repairs.json");
		let (reader, writer) = UnixDatagram::pair()?;
		reader.set_nonblocking(true)?;
		let mut exec = Execution::open(path.clone(), reader.try_clone()?)?;
		let revision = "a".repeat(32);
		exec.update(|j, t| j.start(revision.clone(), Scope::Operator("rooms".into()), "version".into(), t))?;
		exec.boundary(&revision, Some("room/a"))?;
		drop(exec);
		let mut exec = Execution::open(path.clone(), reader)?;
		assert_eq!(exec.journal.current.as_ref().unwrap().state, State::Interrupted);
		assert!(exec.boundary(&revision, Some("room/b")).is_err());
		exec.update(|j, t| j.resume("b".repeat(32), "version", t))?;
		let pause = |rev: &str| writer.send(json!({"revision":rev,"work":{"action":"pause"}}).to_string().as_bytes());
		pause(&"c".repeat(32))?;
		exec.boundary(&revision, Some("room/a"))?;
		pause(&revision)?;
		assert!(exec.boundary(&revision, Some("room/b")).is_err());
		let persisted: Journal = serde_json::from_slice(&fs::read(&path)?)?;
		let run = persisted.current.unwrap();
		assert_eq!(run.state, State::Paused);
		assert_eq!(run.completed, ["room/a"]);
		assert_eq!(run.pending, None);
		fs::remove_file(path)?;
		fs::remove_dir(root)?;
		assert!(exec.update(|j, t| j.resume("d".repeat(32), "version", t)).is_err());
		assert!(!exec.running());
		Ok(())
	}
}
