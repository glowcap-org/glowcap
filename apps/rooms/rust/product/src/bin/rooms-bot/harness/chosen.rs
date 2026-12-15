//! The settings a member chose in a saved agent session. The bot puts them
//! back each time the agent starts again on that session, so a choice lasts
//! as long as the session does. A choice counts once the agent accepts it,
//! and a choice the agent no longer takes is forgotten. The set lives beside
//! the saved session id it belongs to, which
//! [`HarnessSessions`](crate::bot::harness_sessions::HarnessSessions) owns.
use rooms_application::agents::thread::{MAX_NAME_BYTES, MAX_SETTINGS, Set, SetValue};
use serde::{Deserialize, Serialize};
use std::{
	collections::BTreeMap,
	sync::{Arc, Mutex, PoisonError},
};
use tokio::sync::Notify;

/// The settings a member chose in one session, one per setting, oldest
/// choice first. It holds at most the [`MAX_SETTINGS`] a thread shows, each
/// with an id and a value no longer than [`MAX_NAME_BYTES`].
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(try_from = "Vec<Set>", into = "Vec<Set>")]
pub struct Chosen(Vec<Set>);

impl Chosen {
	pub fn is_empty(&self) -> bool {
		self.0.is_empty()
	}

	/// The choices, oldest first.
	pub fn iter(&self) -> std::slice::Iter<'_, Set> {
		self.0.iter()
	}

	/// The agent accepted `set`, which replaces an earlier choice of the same
	/// setting and becomes the newest. Past [`MAX_SETTINGS`] the oldest choice
	/// is forgotten, and a set with a name longer than a setting's is not
	/// kept. Says whether the choices changed.
	pub fn chose(&mut self, set: Set) -> bool {
		if !fits(&set) || self.0.last() == Some(&set) {
			return false;
		}
		self.0.retain(|chosen| chosen.id != set.id);
		self.0.push(set);
		if self.0.len() > MAX_SETTINGS {
			self.0.remove(0);
		}
		true
	}

	/// The choices `self` holds that `now` no longer holds for their setting.
	pub fn gone_from<'a>(&'a self, now: &'a Self) -> impl Iterator<Item = &'a Set> {
		self.iter().filter(|set| !now.iter().any(|kept| kept.id == set.id))
	}
}

/// Whether `set` names its setting and value within a thread's bounds.
fn fits(set: &Set) -> bool {
	set.id.len() <= MAX_NAME_BYTES
		&& match &set.value {
			SetValue::Choice(value) => value.len() <= MAX_NAME_BYTES,
			SetValue::Toggle(_) => true,
		}
}

/// Why a stored set of choices is refused.
#[derive(Debug, PartialEq, Eq)]
pub enum Invalid {
	/// More choices than a thread shows settings.
	TooMany,
	/// A setting's id or value longer than a thread's names.
	TooLong(String),
	/// One setting chosen twice.
	Twice(String),
}

impl std::fmt::Display for Invalid {
	fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
		match self {
			Self::TooMany => write!(f, "a saved session holds more than {MAX_SETTINGS} chosen settings"),
			Self::TooLong(id) => write!(
				f,
				"a saved session's choice of the setting {id} is longer than {MAX_NAME_BYTES} bytes"
			),
			Self::Twice(id) => write!(f, "a saved session chooses the setting {id} twice"),
		}
	}
}

impl TryFrom<Vec<Set>> for Chosen {
	type Error = Invalid;

	fn try_from(sets: Vec<Set>) -> Result<Self, Self::Error> {
		if sets.len() > MAX_SETTINGS {
			return Err(Invalid::TooMany);
		}
		for (at, set) in sets.iter().enumerate() {
			// The id named is cut to the bound, so the line stays bounded too.
			let named = || set.id.chars().take(MAX_NAME_BYTES).collect();
			if !fits(set) {
				return Err(Invalid::TooLong(named()));
			}
			if sets[..at].iter().any(|before| before.id == set.id) {
				return Err(Invalid::Twice(named()));
			}
		}
		Ok(Self(sets))
	}
}

impl From<Chosen> for Vec<Set> {
	fn from(chosen: Chosen) -> Self {
		chosen.0
	}
}

/// The words a line uses for a toggle's value.
pub fn toggle_word(on: bool) -> &'static str {
	if on { "on" } else { "off" }
}

/// How `bot.log` names a choice: its setting's id and its value, a choice
/// in quotes and a toggle as on or off.
pub fn logged(set: &Set) -> String {
	match &set.value {
		SetValue::Choice(value) => format!("{} set to \"{value}\"", set.id),
		SetValue::Toggle(on) => format!("{} set to {}", set.id, toggle_word(*on)),
	}
}

/// A saved session a run resumes, with the settings a member chose in it,
/// which the run puts back before its first prompt.
#[derive(Clone, Debug)]
pub struct Resume {
	pub id: String,
	pub chosen: Chosen,
}

/// The choices each live session last reported, by session id, until the
/// store keeps them. A session reports its whole set each time it changes,
/// so only the latest of each waits, and the sessions that wait are those of
/// the processes that ran since the store last took them.
#[derive(Clone, Default)]
pub struct Choices(Arc<Waiting>);

#[derive(Default)]
struct Waiting {
	latest: Mutex<BTreeMap<String, Chosen>>,
	told: Notify,
}

impl Choices {
	/// `session` now holds `chosen`.
	pub fn tell(&self, session: String, chosen: Chosen) {
		self.0
			.latest
			.lock()
			.unwrap_or_else(PoisonError::into_inner)
			.insert(session, chosen);
		self.0.told.notify_one();
	}

	/// Every report that waits, taken.
	pub fn take(&self) -> BTreeMap<String, Chosen> {
		std::mem::take(&mut *self.0.latest.lock().unwrap_or_else(PoisonError::into_inner))
	}

	/// A report of `session` taken and not kept waits again, unless a newer
	/// one came meanwhile. It wakes no waiter, so the next report, start, or
	/// drain tries it again.
	pub fn put_back(&self, session: String, chosen: Chosen) {
		let mut latest = self.0.latest.lock().unwrap_or_else(PoisonError::into_inner);
		latest.entry(session).or_insert(chosen);
	}

	/// Wait until a report comes after the last wait.
	pub async fn told(&self) {
		self.0.told.notified().await;
	}
}

#[cfg(test)]
mod tests {
	use super::*;

	fn set(id: &str, value: &str) -> Set {
		Set {
			id: id.into(),
			value: SetValue::Choice(value.into()),
		}
	}

	#[test]
	fn a_later_choice_of_a_setting_replaces_the_earlier_and_goes_last() {
		let mut chosen = Chosen::default();
		assert!(chosen.chose(set("model", "small")));
		assert!(chosen.chose(set("effort", "high")));
		assert!(chosen.chose(set("model", "large")));
		assert!(
			!chosen.chose(set("model", "large")),
			"the same choice again changes nothing"
		);
		assert_eq!(chosen.0, [set("effort", "high"), set("model", "large")]);
	}

	#[test]
	fn choices_stay_within_what_a_thread_shows() {
		let mut chosen = Chosen::default();
		for n in 0..=MAX_SETTINGS {
			chosen.chose(set(&format!("s{n}"), "v"));
		}
		assert_eq!(chosen.0.len(), MAX_SETTINGS);
		assert_eq!(chosen.0[0].id, "s1", "the oldest choice goes first");
		assert!(!chosen.chose(set("model", &"v".repeat(MAX_NAME_BYTES + 1))));
		let read = |sets: Vec<Set>| serde_json::from_value::<Chosen>(serde_json::to_value(sets).unwrap());
		assert!(read(vec![set("model", "a"), set("model", "b")]).is_err());
		assert!(read((0..=MAX_SETTINGS).map(|n| set(&format!("s{n}"), "v")).collect()).is_err());
	}

	/// A report put back waits again under a newer one, and wakes no one.
	#[tokio::test]
	async fn a_report_put_back_yields_to_a_newer_one_and_wakes_no_one() {
		let choices = Choices::default();
		let mut small = Chosen::default();
		small.chose(set("model", "small"));
		let mut large = Chosen::default();
		large.chose(set("model", "large"));
		choices.put_back("s1".into(), small.clone());
		let woken = tokio::time::timeout(std::time::Duration::from_millis(20), choices.told()).await;
		assert!(woken.is_err(), "a put-back wakes no keeper");
		assert_eq!(choices.take(), BTreeMap::from([("s1".to_owned(), small.clone())]));
		choices.tell("s1".into(), large.clone());
		choices.put_back("s1".into(), small);
		assert_eq!(choices.take(), BTreeMap::from([("s1".to_owned(), large)]));
	}
}
