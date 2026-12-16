//! A membership report as every page reads it, from the session's activity.
use super::{MembershipReport, MembershipTarget, Place, Retired};

impl MembershipTarget {
	/// This target as a report names it. A leave adds the place it leaves,
	/// as the person names it, and whether its row changed or went.
	pub fn data(&self) -> serde_json::Value {
		let (kind, id) = self.parts();
		let Self::Leave { place, retired, .. } = self else {
			return serde_json::json!({"kind": kind, "id": id});
		};
		let retired = match retired {
			Retired::Changed => "changed",
			Retired::Removed => "removed",
		};
		let (of, name) = match place {
			Place::Directory { .. } => ("directory", ""),
			Place::Room { room, .. } => ("room", room.as_str()),
			Place::Direct { peer, .. } => ("direct", peer.as_str()),
		};
		serde_json::json!({
			"kind": kind, "id": id, "of": of, "directory": place.directory(), "name": name, "retired": retired,
		})
	}
}
impl MembershipReport {
	/// This report as every page reads it, or the supervision's own failure.
	pub fn data(report: core::result::Result<&Self, &crate::Error>) -> serde_json::Value {
		match report {
			Ok(report) => serde_json::json!({
				"ready": report.ready,
				"failures": report.failures.iter().map(|(target, error)| {
					let mut failure = serde_json::json!({
						"target": target.data(), "reason": error.to_string(), "failure": error.projection().value(),
					});
					// A leave the place refused for good is not tried again.
					if matches!(target, MembershipTarget::Leave { .. })
						&& crate::session::managed::supervision::retirement::final_leave(error)
					{
						failure["final"] = true.into();
					}
					failure
				}).collect::<Vec<_>>(),
				"answered": report.answered,
				"retrying": report.retrying,
				"leavesAnswered": report.leaves_answered,
				"leavesRetrying": report.leaves_retrying,
			}),
			Err(error) => serde_json::json!({
				"ready": 0, "failures": [], "sourceFailure": error.to_string(), "failure": error.projection().value(),
			}),
		}
	}
}
