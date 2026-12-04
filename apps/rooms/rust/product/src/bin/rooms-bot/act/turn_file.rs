//! The file that names a conversation's turn under way. A harness process
//! can outlive one turn, so the turn a verb acts for is read from this file
//! as the verb starts, not from the process's environment. The bot writes it
//! before each run of the harness and removes it when the run ends, so a verb
//! that runs between turns finds no turn.
use crate::bot::{error::Error, ledger::TurnId, rooms::Spot, store};
use serde::{Deserialize, Serialize};
use std::{
	path::Path,
	time::{Duration, SystemTime, UNIX_EPOCH},
};

/// The most a turn file holds.
const MAX_TURN_FILE_BYTES: usize = 256;

/// The variable that names the turn file of the conversation a harness
/// serves.
pub const TURN_FILE: &str = "GLOWCAP_ROOMS_TURN_FILE";

/// What the turn file holds.
#[derive(Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Current {
	/// The ledger id of the turn.
	pub id: u64,
	/// When the turn's reply deadline passes, in milliseconds since the Unix
	/// epoch. It is the one record of that deadline a verb can read.
	pub ends: Option<u64>,
	/// Where the lines the turn sends belong: the thread the turn answers,
	/// or the main stream.
	#[serde(default, skip_serializing_if = "Spot::is_main")]
	pub place: Spot,
}

impl Current {
	/// The turn `id`, which sends its lines to `place`, whose reply deadline passes `left` from now. A clock
	/// before the epoch leaves the deadline unrecorded, and a verb then waits
	/// its shortest time.
	pub fn new(id: TurnId, place: Spot, left: Duration) -> Self {
		let ends = SystemTime::now()
			.checked_add(left)
			.and_then(|at| at.duration_since(UNIX_EPOCH).ok())
			.and_then(|ends| u64::try_from(ends.as_millis()).ok());
		Self { id: id.0, ends, place }
	}

	/// When the turn's reply deadline passes.
	pub fn deadline(&self) -> Option<SystemTime> {
		self.ends.map(|millis| UNIX_EPOCH + Duration::from_millis(millis))
	}

	/// Write this as the turn under way at `path`.
	pub fn write(&self, path: &Path) -> Result<(), Error> {
		let (directory, name) = parts(path)?;
		let text = serde_json::to_string(self).map_err(|error| Error::Usage(error.to_string()))?;
		rooms_platform::storage::atomic::replace_at(directory, name, [text.as_bytes()])?;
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
