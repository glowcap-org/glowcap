//! The file that names a conversation's turn under way. A harness process
//! can outlive one turn, so the turn a verb acts for is read from this file
//! as the verb starts, not from the process's environment. The bot writes it
//! before each run of the harness and removes it when the run ends, so a verb
//! that runs between turns finds no turn.
use crate::bot::{error::Error, ledger::TurnId, nonce, rooms::Spot, store};
use serde::{Deserialize, Serialize};
use std::{
	path::{Path, PathBuf},
	time::{Duration, SystemTime, UNIX_EPOCH},
};

/// The most a turn file holds.
const MAX_TURN_FILE_BYTES: usize = 32 * 1024;

/// The variable that names the turn file of the conversation a harness
/// serves.
pub const TURN_FILE: &str = "GLOWCAP_ROOMS_TURN_FILE";

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Route {
	pub conversation: String,
	pub token: String,
}

impl Route {
	pub fn new(conversation: &str) -> Result<Self, Error> {
		Ok(Self {
			conversation: conversation.into(),
			token: nonce::hex()?,
		})
	}

	pub fn prompt(&self, kind: super::super::rooms::Kind, prompt: &str) -> String {
		// An offered provider command is forwarded as its command line. It
		// receives no Rooms action token through its arguments.
		if prompt.starts_with('/') {
			return prompt.to_owned();
		}
		let kind = if kind == super::super::rooms::Kind::Room {
			"room"
		} else {
			"DM"
		};
		format!(
			"Current Rooms conversation ({kind}): {}\nFor Rooms action commands in this turn use --turn {}.\n\n{prompt}",
			serde_json::json!(self.conversation),
			self.token,
		)
	}
}

/// The action names a harness can expose for this turn.
/// A listing supplies no credentials. Dispatch still checks the ledger, route
/// and live session grant before acting.
pub type Tools = std::collections::BTreeSet<String>;

/// What the turn file holds.
#[derive(Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Current {
	pub tools: Tools,
	/// Public tool generation, renewed even on retry of the same ledger id.
	pub generation: String,
	pub serving_pid: u32,
	/// The ledger id of the turn.
	pub id: u64,
	/// When the turn's reply deadline passes, in milliseconds since the Unix
	/// epoch. It is the one record of that deadline a verb can read. The
	/// bot renews it as the agent's work moves the deadline.
	pub ends: Option<u64>,
	/// Where the lines the turn sends belong: the thread the turn answers,
	/// or the main stream.
	#[serde(default, skip_serializing_if = "Spot::is_main")]
	pub place: Spot,
	/// The configured project directory this turn's harness uses.
	#[serde(default, skip_serializing_if = "Option::is_none")]
	pub workdir: Option<PathBuf>,
	#[serde(default, skip_serializing_if = "Option::is_none")]
	pub route: Option<Route>,
}

impl Current {
	/// The turn `id`, which sends its lines to `place`, whose reply deadline passes `left` from now. A clock
	/// before the epoch leaves the deadline unrecorded, and a verb then waits
	/// its shortest time.
	pub fn new(id: TurnId, place: Spot, left: Duration, workdir: Option<PathBuf>) -> Result<Self, Error> {
		let ends = ends_in(left);
		Ok(Self {
			generation: nonce::hex()?,
			serving_pid: std::process::id(),
			tools: Tools::new(),
			id: id.0,
			ends,
			place,
			workdir,
			route: None,
		})
	}

	/// A crash can leave the last turn file behind. The process that wrote it
	/// must still hold the bot directory's published status.
	pub fn serving(&self, root: &Path) -> Result<bool, Error> {
		let pid = crate::bot::status::published(root)?.and_then(|facts| facts["pid"].as_u64());
		Ok(pid == Some(u64::from(self.serving_pid)))
	}

	/// Record that the reply deadline now passes `left` from now.
	pub fn ending(&mut self, left: Duration) {
		self.ends = ends_in(left);
	}

	/// The turn is serving and its reply deadline has not passed. A tool
	/// call needs both.
	pub fn live(&self, root: &Path) -> Result<bool, Error> {
		if self.deadline().is_none_or(|deadline| deadline <= SystemTime::now()) {
			return Ok(false);
		}
		self.serving(root)
	}

	/// When the turn's reply deadline passes.
	pub fn deadline(&self) -> Option<SystemTime> {
		self.ends.map(|millis| UNIX_EPOCH + Duration::from_millis(millis))
	}

	/// Write this as the turn under way at `path`.
	pub fn write(&self, path: &Path) -> Result<(), Error> {
		let (directory, name) = parts(path)?;
		let bytes = store::encode(name, self, MAX_TURN_FILE_BYTES)?;
		rooms_platform::storage::atomic::replace_at(directory, name, [bytes.as_slice()])?;
		Ok(())
	}

	/// The turn under way, from the file `TURN_FILE` names. None means no
	/// turn is under way.
	pub fn read() -> Result<Option<Self>, Error> {
		let Some(path) = std::env::var_os(TURN_FILE).filter(|value| !value.is_empty()) else {
			return Ok(None);
		};
		let (directory, name) = parts(Path::new(&path))?;
		store::read_unleased_bounded(directory, name, MAX_TURN_FILE_BYTES)
	}
}

/// The time `left` from now, in milliseconds since the Unix epoch.
fn ends_in(left: Duration) -> Option<u64> {
	SystemTime::now()
		.checked_add(left)
		.and_then(|at| at.duration_since(UNIX_EPOCH).ok())
		.and_then(|ends| u64::try_from(ends.as_millis()).ok())
}

fn parts(path: &Path) -> Result<(&Path, &str), Error> {
	match (path.parent(), path.file_name().and_then(|name| name.to_str())) {
		(Some(directory), Some(name)) => Ok((directory, name)),
		_ => Err(Error::Usage(format!("{} is not a turn file path", path.display()))),
	}
}

/// Remove the turn file at `path`, so verbs run after the turn find none.
pub fn clear(path: &Path) -> Result<(), Error> {
	match std::fs::remove_file(path) {
		Ok(()) => Ok(()),
		Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(()),
		Err(error) => Err(Error::io("removing the turn file")(error)),
	}
}
