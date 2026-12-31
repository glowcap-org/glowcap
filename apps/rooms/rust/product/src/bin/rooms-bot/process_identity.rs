//! What names one process for ever, though the system reuses its number. The
//! bot checks it before it signals a harness group it recorded (`group.rs`),
//! and a verb writes its own into the action it claims, so the bot can tell a
//! verb still at work from one that ended (`opens/action.rs`).
//!
//! On Linux it is the boot id and the start time from `/proc/<pid>/stat`.
//! Elsewhere there is no such evidence.
use serde::{Deserialize, Serialize};

/// What tells a process apart from a later one with its number.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Identity {
	pub boot: String,
	pub start: u64,
}

/// What `/proc/<pid>/stat` says of a process: its state letter and its start
/// time in clock ticks since boot.
#[cfg(target_os = "linux")]
struct Stat {
	state: char,
	start: u64,
}

#[cfg(target_os = "linux")]
fn stat(pid: u32) -> Result<Stat, std::io::Error> {
	let text = std::fs::read_to_string(format!("/proc/{pid}/stat"))?;
	// The command name may hold spaces and parentheses, so fields are counted
	// from the last closing parenthesis. The state is field 3 and the start
	// time field 22.
	let unreadable = || std::io::Error::other("not a /proc stat line");
	let (_, fields) = text.rsplit_once(')').ok_or_else(unreadable)?;
	let mut fields = fields.split_whitespace();
	let state = fields
		.next()
		.and_then(|state| state.chars().next())
		.ok_or_else(unreadable)?;
	let start = fields
		.nth(18)
		.and_then(|start| start.parse().ok())
		.ok_or_else(unreadable)?;
	Ok(Stat { state, start })
}

#[cfg(target_os = "linux")]
fn boot_id() -> Result<String, std::io::Error> {
	Ok(std::fs::read_to_string("/proc/sys/kernel/random/boot_id")?
		.trim()
		.to_owned())
}

/// The identity of a running process, where the platform gives one.
#[cfg(target_os = "linux")]
pub fn identity(pid: u32) -> Option<Identity> {
	Some(Identity {
		boot: boot_id().ok()?,
		start: stat(pid).ok()?.start,
	})
}

#[cfg(not(target_os = "linux"))]
pub fn identity(_pid: u32) -> Option<Identity> {
	None
}

/// A verb process as it wrote itself into its claim: its number, what tells
/// it apart from a later process with that number, and the process-number
/// namespace the number is in. The number means something only to a reader in
/// the same namespace, so a reader in another never judges it.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct VerbProcess {
	pid: u32,
	identity: Identity,
	namespace: String,
}

/// Whether a recorded verb process is still running, as far as the reader can
/// tell.
#[derive(Debug, PartialEq, Eq)]
#[cfg_attr(
	not(target_os = "linux"),
	expect(dead_code, reason = "only Linux can establish that a recorded verb is alive or gone")
)]
pub enum Presence {
	/// The process runs.
	Alive,
	/// Definitely not running: no such process, another process with that
	/// number (a different start time), a process that has ended and waits to
	/// be reaped, or a different boot.
	Gone,
	/// The reader cannot tell, for the reason given: a platform with no
	/// evidence, a namespace that is not the writer's, or a read that failed.
	Unknown(String),
}

#[cfg(target_os = "linux")]
fn namespace() -> Result<String, std::io::Error> {
	Ok(std::fs::read_link("/proc/self/ns/pid")?.to_string_lossy().into_owned())
}

impl VerbProcess {
	/// This process, or none where the platform or a failed read gives no
	/// evidence. A claim written then names no verb and stays with its verb.
	pub fn this_process() -> Option<Self> {
		Self::of(std::process::id())
	}

	/// The process `pid`, in this process's namespace, as it runs now.
	#[cfg(target_os = "linux")]
	pub fn of(pid: u32) -> Option<Self> {
		Some(Self {
			pid,
			identity: identity(pid)?,
			namespace: namespace().ok()?,
		})
	}

	#[cfg(not(target_os = "linux"))]
	pub fn of(_pid: u32) -> Option<Self> {
		None
	}

	/// Whether the recorded process runs. Only a definite "no such process, or
	/// another start" reads as gone, so a read that fails or a namespace that
	/// is not the reader's leaves the verb holding its claim.
	///
	/// A process number is reused only after the numbers wrap, and a process
	/// that takes the number later starts later in the same boot (and in
	/// another boot has another boot id), so the pair of number and start time
	/// names one process for ever.
	#[cfg(target_os = "linux")]
	pub fn presence(&self) -> Presence {
		let unreadable = |what: &str, error: std::io::Error| Presence::Unknown(format!("{what}: {error}"));
		match namespace() {
			Ok(own) if own == self.namespace => {}
			Ok(_) => return Presence::Unknown("the verb runs in another process-number namespace".into()),
			Err(error) => return unreadable("reading this process's namespace", error),
		}
		match boot_id() {
			Ok(boot) if boot != self.identity.boot => return Presence::Gone,
			Ok(_) => {}
			Err(error) => return unreadable("reading the boot id", error),
		}
		match stat(self.pid) {
			Ok(Stat { state: 'Z' | 'X', .. }) => Presence::Gone,
			Ok(Stat { start, .. }) if start != self.identity.start => Presence::Gone,
			Ok(_) => Presence::Alive,
			Err(error) if error.kind() == std::io::ErrorKind::NotFound => Presence::Gone,
			Err(error) => unreadable("reading the verb's process", error),
		}
	}

	#[cfg(not(target_os = "linux"))]
	pub fn presence(&self) -> Presence {
		Presence::Unknown("this platform gives no way to tell whether a process runs".into())
	}
}

#[cfg(test)]
mod tests;
