//! Project private observations into public rows and revision-bound offers.
use super::*;

/// A bot summarizes its session and membership checks. Each also has a row of
/// its own so an operator can prepare a room manager before starting the bot.
/// Each offer and its prerequisites come from the same observation.
#[derive(Default, serde::Serialize)]
struct Row<'a> {
	#[serde(skip_serializing_if = "Option::is_none")]
	access: Option<String>,
	status: State,
	messages: Vec<std::borrow::Cow<'a, str>>,
	needs: Vec<Step>,
	rooms: Vec<&'a str>,
}
impl<'a> Row<'a> {
	fn add(&mut self, check: Option<&'a Condition>, room: Option<&str>) {
		let Some(check) = check else {
			self.status = self.status.max(State::Unchecked);
			return;
		};
		// The host diagnostic keeps the exact step. For a public row the
		// failing step or the unmet prerequisite already explains the block.
		if check.status == State::Skipped {
			self.status = self.status.max(State::Failed);
			return;
		}
		self.status = self.status.max(check.status);
		self.messages.extend(check.messages.iter().map(|message| match room {
			Some(name) => format!("#{name}: {message}").into(),
			None => message.as_str().into(),
		}));
	}
}

impl Report {
	fn session_name<'a>(&'a self, session: &'a str) -> &'a str {
		if session == SHARED {
			self.target["owner"].as_str().unwrap_or(session)
		} else {
			self.target["bots"][session]["nickname"].as_str().unwrap_or(session)
		}
	}
	fn access(&self, key: &Step) -> Option<String> {
		Some(match key {
			Step::Operation(session, id) => format!("{} receives directory {id}", self.session_name(session)),
			Step::Control(bot, session) => {
				format!("{} operates {}", self.session_name(session), self.session_name(bot))
			}
			Step::Seat(session, room) => {
				format!("{} joins #{room}", self.session_name(session))
			}
			_ => return None,
		})
	}
	// A verified agent can still have pending profile or membership
	// work. An operator approving only its link cannot approve those
	// changes by implication. Dependencies always point to earlier layers.
	fn ready(&self, key: &Step) -> bool {
		self.conditions.get(key).is_some_and(|row| row.status == State::Current)
			&& self
				.dependencies
				.get(key)
				.is_some_and(|deps| deps.iter().all(|dep| self.ready(dep)))
	}
	fn row<'a>(&'a self, key: &Step, deps: &'a [Step]) -> Row<'a> {
		let mut row = Row {
			access: self.access(key),
			..Row::default()
		};
		for dep in deps {
			let required = match (key, dep) {
				(Step::Agent(_), Step::Session(_)) => {
					row.add(self.conditions.get(dep), None);
					Step::Owner
				}
				(Step::Agent(_), Step::Seat(_, room)) => {
					row.rooms.push(room);
					row.add(self.conditions.get(dep), Some(room));
					Step::Room(room.clone())
				}
				(Step::Agent(_), Step::Room(room)) => {
					row.rooms.push(room);
					dep.clone()
				}
				_ => dep.clone(),
			};
			match self.conditions.get(&required).map(|c| c.status) {
				None => row.status = row.status.max(State::Unchecked),
				Some(State::Current) if self.ready(&required) => {}
				Some(_) => row.needs.push(required),
			}
		}
		row.add(self.conditions.get(key), None);
		row
	}

	pub(super) fn rows(&self, review: bool) -> (Value, Value) {
		let mut rows: BTreeMap<_, _> = self
			.dependencies
			.iter()
			.map(|(key, deps)| (key, self.row(key, deps)))
			.collect();
		// Stops and deployment failures are visible but never approvable.
		let published = if review { offers(&rows) } else { json!({}) };
		for (key, condition) in &self.conditions {
			if matches!(key, Step::Deployment | Step::Stop(_)) {
				let mut row = Row::default();
				if matches!(key, Step::Stop(_)) && condition.status == State::Skipped {
					row.messages
						.push("Verify the running members before stopping this bot.".into());
				}
				row.add(Some(condition), None);
				rows.insert(key, row);
			}
		}
		(json!(rows), published)
	}
}

fn offers(rows: &BTreeMap<&Step, Row<'_>>) -> Value {
	let mut offers = BTreeMap::new();
	let mut blocked = vec![];
	for (&key, row) in rows {
		if !row.needs.is_empty() || !matches!(row.status, State::Current | State::Pending) {
			blocked.push(key);
		} else if row.status == State::Pending {
			offers.insert(key, true);
		}
	}
	let mut published = json!(offers);
	for section in ["rooms", "bots", "access", "memberships"] {
		if !blocked.iter().any(|key| key.selected(section)) && offers.keys().any(|key| key.selected(section)) {
			published[section] = Value::Bool(true);
		}
	}
	published
}
