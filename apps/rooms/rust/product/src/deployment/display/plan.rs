//! Choose the rows to print before counting or laying them out. The controller
//! also publishes each session and seat separately for individual repairs.
use super::{Map, Value};
use std::collections::BTreeMap;

#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub(super) enum Section {
	Unknown,
	Failed,
	Working,
	Waiting,
	Destroy,
	Stops,
	Rooms,
	Sessions,
	Bots,
	Memberships,
	Grants,
	Unchecked,
	CurrentBots,
	CurrentAccess,
	Absent,
}

impl Section {
	pub fn title(self) -> &'static str {
		match self {
			Self::Unknown => "Outcome unknown",
			Self::Failed => "Needs attention",
			Self::Working => "In progress",
			Self::Waiting => "Waiting for prerequisites",
			Self::Destroy => "Bots to permanently remove",
			Self::Stops => "Bots to stop",
			Self::Rooms => "Session and rooms",
			Self::Sessions => "Bot sessions to prepare",
			Self::Bots => "Bots to update",
			Self::Memberships => "Memberships to grant",
			Self::Grants => "Links to grant",
			Self::Unchecked => "Not checked",
			Self::CurrentBots => "Current bots",
			Self::CurrentAccess => "Current access",
			Self::Absent => "Confirmed absent",
		}
	}
	fn for_row(key: &str, row: &Value, cached: bool) -> Option<Self> {
		Some(match row["status"].as_str() {
			Some("current") if row["access"].is_string() => Self::CurrentAccess,
			Some("current") if key.starts_with("bot/") => Self::CurrentBots,
			Some("current") if key.starts_with("remove/") => Self::Absent,
			Some("current") => return None,
			Some("unchecked") if !cached => return None,
			Some("unknown") => Self::Unknown,
			Some("failed") => Self::Failed,
			Some("working") => Self::Working,
			Some("waiting") => Self::Waiting,
			Some("pending") if key.starts_with("session/") => Self::Sessions,
			Some("pending") if key.starts_with("seat/") => Self::Memberships,
			Some("pending") if row["access"].is_string() => Self::Grants,
			Some("pending") if key.starts_with("remove/") => Self::Destroy,
			Some("pending") if key.starts_with("stop/") => Self::Stops,
			Some("pending") if key.starts_with("bot/") => Self::Bots,
			Some("pending") => Self::Rooms,
			_ => Self::Unchecked,
		})
	}
}

pub(super) type Item<'a> = (&'a str, &'a Value);
#[derive(Default)]
pub(super) struct Plan<'a> {
	pub groups: BTreeMap<Section, Vec<Item<'a>>>,
	pub current: usize,
	pub pending: usize,
}

impl<'a> Plan<'a> {
	pub fn new(rows: &'a Map<String, Value>, cached: bool) -> Self {
		let mut plan = Self::default();
		for (key, row) in rows {
			if covered(rows, key, row) {
				continue;
			}
			plan.current += usize::from(row["status"] == "current");
			plan.pending += usize::from(row["status"] == "pending");
			if let Some(section) = Section::for_row(key, row, cached) {
				plan.groups.entry(section).or_default().push((key, row));
			}
		}
		plan
	}
}

// A complete bot row already includes its session changes and every seat.
// Keep independent actions when the bot is blocked or only partly observed.
pub(super) fn summarizes(bot: &Value) -> bool {
	matches!(bot["status"].as_str(), Some("current" | "pending")) && bot["needs"].as_array().is_some_and(Vec::is_empty)
}

fn covered(rows: &Map<String, Value>, key: &str, row: &Value) -> bool {
	let member = key
		.strip_prefix("session/")
		.or_else(|| key.strip_prefix("seat/")?.split_once('/').map(|(name, _)| name));
	let Some(bot) = member.and_then(|name| rows.get(&format!("bot/{name}"))) else {
		return false;
	};
	matches!(row["status"].as_str(), Some("current" | "pending")) && summarizes(bot)
}
