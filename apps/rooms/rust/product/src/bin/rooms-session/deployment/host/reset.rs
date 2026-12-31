//! Reset progress outlives both the provider and the controller process.
use super::{self as host, Result};
use serde_json::{Value, json};
use std::{
	fs,
	path::{Path, PathBuf},
};
pub fn pending(root: &Path) -> PathBuf {
	root.join("console/reset-pending.json")
}
pub fn rebuilding(root: &Path) -> PathBuf {
	root.join("console/reset-rebuild.json")
}
pub const INTERRUPTED: &str = "Reset is incomplete. Some data may already be gone. If the reset stopped, the host administrator can run configure --reset, review what remains and confirm the new preview.";
pub const REBUILD: &str = "Rooms data was reset. The host administrator can finish with configure --apply, after deployment up if the base is down. The reset must not be repeated.";
/// The on-disk transition is authoritative even if teardown failed between
/// the rename and the directory sync, or the host never received its reply.
#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Progress {
	Idle,
	Interrupted,
	Rebuilding,
}
impl Progress {
	pub fn read(root: &Path) -> Result<Self> {
		Ok(if pending(root).try_exists()? {
			Self::Interrupted
		} else if rebuilding(root).try_exists()? {
			Self::Rebuilding
		} else {
			Self::Idle
		})
	}
	pub fn describe(self, report: &mut Value) {
		match self {
			Self::Idle => return,
			Self::Interrupted => report["summary"] = json!(INTERRUPTED),
			Self::Rebuilding => {
				report["summary"] = json!(REBUILD);
				report["reset"] = json!(true);
				report["rebuilding"] = json!(true);
			}
		}
		report["converged"] = json!(false);
	}
}
pub fn finish_rebuild(root: &Path) -> Result<()> {
	// Retire the old projection before clearing the durable marker.
	// A one-shot controller has no watch cycle to replace it.
	host::retire_view(root)?;
	fs::remove_file(rebuilding(root))?;
	fs::File::open(root.join("console"))?.sync_all()?;
	Ok(())
}
