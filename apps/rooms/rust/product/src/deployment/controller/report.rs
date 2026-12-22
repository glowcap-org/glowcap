//! One condition per resource, replaced on observation. A pending action
//! has a private identity. Only its human description enters a report.
use super::{Baseline, Observation, Result, Step, schedule};
use crate::deployment::Fault;
use crate::deployment::baseline::SHARED;
use serde_json::{Value, json};
use std::collections::BTreeMap;
/// The longest cause a condition shows.
const MAX_SHOWN: usize = 320;
#[derive(Default, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, serde::Serialize)]
#[serde(rename_all = "lowercase")]
enum State {
	#[default]
	Current,
	Pending,
	Unchecked,
	Working,
	Skipped,
	Failed,
	Unknown,
}
#[derive(serde::Serialize)]
struct Condition {
	status: State,
	messages: Vec<String>,
}
pub enum Publication<'a> {
	Review,
	Detail,
	Active { request: &'a str, node: &'a str },
	Closed,
}

#[derive(Default)]
pub struct Report {
	target: Value,
	pub(super) dependencies: schedule::Dependencies,
	generation: Option<String>,
	conditions: BTreeMap<Step, Condition>,
	pub failed: bool,
}
impl Report {
	pub fn target(&mut self, cfg: &Baseline, dependencies: schedule::Dependencies) -> Result<&str> {
		self.target = serde_json::to_value(cfg)?;
		self.dependencies = dependencies;
		Ok(self.generation.insert(cfg.generation()?))
	}
	pub fn observe(&mut self, key: &Step, obs: &Observation) {
		let status = if obs.changes.is_empty() {
			State::Current
		} else {
			State::Pending
		};
		let mut messages = Vec::with_capacity(obs.changes.len());
		for change in &obs.changes {
			change.describe(&mut messages);
		}
		self.conditions.insert(key.clone(), Condition { status, messages });
	}
	fn stop(&mut self, key: &Step, status: State, message: String) {
		self.failed = true;
		self.conditions.insert(
			key.clone(),
			Condition {
				status,
				messages: vec![message],
			},
		);
	}
	pub fn skip(&mut self, key: &Step, prerequisite: &Step) {
		self.stop(key, State::Skipped, format!("Requires {prerequisite}"));
	}
	pub fn block(&mut self, key: &Step, reason: String) {
		self.stop(key, State::Failed, reason);
	}
	/// Record why `key` stopped. The page shows a sentence this module wrote.
	/// Any other cause goes to the controller's output, which the page names.
	pub fn fail(&mut self, uncertain: bool, key: &Step, error: &Fault, action: &str) {
		let fits = |sentence: &&str| sentence.len() <= MAX_SHOWN && !sentence.chars().any(char::is_control);
		let safe = error.shown().filter(fits).unwrap_or_else(|| {
			eprintln!("{key}: {error}");
			"Request refused. The deployment controller's output has the cause"
		});
		let status = if uncertain { State::Unknown } else { State::Failed };
		self.stop(key, status, format!("{}. {action}", safe.trim_end_matches('.')));
	}
	pub fn working(&mut self, key: &Step) -> Result<()> {
		self.conditions.get_mut(key).ok_or("missing observation")?.status = State::Working;
		Ok(())
	}
	pub fn converged(&self) -> bool {
		!self.failed && self.conditions.values().all(|c| c.status == State::Current)
	}
	pub fn view(&self, revision: &str, publication: Publication<'_>) -> Value {
		let active = match publication {
			Publication::Active { request, node } => json!({"request":request,"node":node}),
			_ => Value::Null,
		};
		let review = matches!(publication, Publication::Review) && !self.conditions.contains_key(&Step::Deployment);
		let (conditions, offers) = if matches!(publication, Publication::Detail) {
			(json!(self.conditions), json!({}))
		} else {
			self.rows(review)
		};
		let done = active.is_null();
		let current = done && self.converged();
		let summary = if !done && !self.conditions.values().any(|c| c.status == State::Working) {
			"Checking the approved repair against the live deployment."
		} else if !done {
			"Applying approved changes."
		} else if self.failed {
			"Incomplete. Check the affected resources."
		} else if current {
			"Verified. No remaining changes."
		} else {
			"Review pending changes before applying."
		};
		let failure = self
			.conditions
			.values()
			.find(|c| matches!(c.status, State::Failed | State::Unknown))
			.and_then(|c| c.messages.first());
		let mut view = json!({
			"revision":revision, "generation":self.generation, "target":self.target,
			"ok":!self.failed, "converged":current, "summary":summary, "failure":failure,
		});
		view["conditions"] = conditions;
		view["offers"] = offers;
		view["active"] = active;
		view
	}
}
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
	fn rows(&self, review: bool) -> (Value, Value) {
		let mut rows = BTreeMap::new();
		let mut offers = BTreeMap::new();
		let mut blocked = vec![];
		for (key, deps) in &self.dependencies {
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
					Some(State::Skipped) => {}
					Some(State::Current) if self.ready(&required) => {}
					Some(_) => row.needs.push(required),
				}
			}
			row.add(self.conditions.get(key), None);
			if !row.needs.is_empty() || !matches!(row.status, State::Current | State::Pending) {
				blocked.push(key);
			} else if review && row.status == State::Pending {
				offers.insert(key, true);
			}
			rows.insert(key, row);
		}
		let mut published = json!(offers);
		for section in ["rooms", "bots", "access", "memberships"] {
			if !blocked.iter().any(|key| key.selected(section)) && offers.keys().any(|key| key.selected(section)) {
				published[section] = Value::Bool(true);
			}
		}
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

#[cfg(test)]
mod tests {
	use super::super::{Change, Scope, live::Management, run::Plan};
	use super::*;
	#[test]
	fn the_page_reads_the_controller_projection() -> Result<()> {
		let expected: Value = serde_json::from_str(include_str!("../../../../../test/operator/deployment.json"))?;
		let cfg: Baseline = serde_json::from_value(expected["target"].clone())?;
		let mut report = Report::default();
		report.target(&cfg, cfg.schedule(Scope::All)?.dependencies)?;
		for key in [
			&Step::Owner,
			&Step::Session("desk".into()),
			&Step::Agent("desk".into()),
			&Step::Operation(SHARED.into(), "diagnostics".into()),
		] {
			report.observe(key, &Observation::new(None, vec![]));
		}
		report.observe(
			&Step::Control("desk".into(), SHARED.into()),
			&Observation::new(None, vec![Change::Control(Some([1; 32]))]),
		);
		report.fail(
			true,
			&Step::Room("desk".into()),
			&Fault::from("Room creation unconfirmed"),
			"Check the room.",
		);
		report.observe(
			&Step::Seat("desk".into(), "desk".into()),
			&Observation::new(None, vec![Change::Seat]),
		);
		let view = report.view("review", Publication::Review);
		for (key, value) in expected.as_object().unwrap() {
			assert_eq!(view[key], *value, "{key}");
		}
		Ok(())
	}

	#[test]
	fn a_new_manager_can_prepare_its_session_before_the_room_or_agent() -> Result<()> {
		let cfg: Baseline = serde_json::from_value(json!({
			"owner":"pat", "rooms":[{"name":"work","manager":"desk","policy":"private"}],
			"bots":{"desk":{"state":"running","harness":"pi","permission":"full"}}
		}))?;
		let mut report = Report::default();
		report.target(&cfg, cfg.schedule(Scope::All)?.dependencies)?;
		report.observe(&Step::Owner, &Observation::new(None, vec![]));
		let session = Step::Session("desk".into());
		let room = Step::Room("work".into());
		let pending = |change| Observation::new(None, vec![change]);
		report.observe(
			&session,
			&pending(Change::Prepare {
				previous: None,
				files: vec!["bot.env"],
				contents: [0; 32],
				project: None,
				agent: None,
			}),
		);
		report.observe(
			&room,
			&pending(Change::Manage {
				policy: "private".into(),
				source: Management::Create,
			}),
		);
		report.observe(&Step::Agent("desk".into()), &pending(Change::Start));
		let (rows, offers) = report.rows(true);
		assert_eq!(rows["room/work"]["needs"], json!(["session/desk"]));
		assert_eq!(offers, json!({"session/desk":true}));
		let current = Observation::new(None, vec![]);
		report.observe(&session, &current);
		assert_eq!(report.rows(true).1, json!({"room/work":true,"rooms":true}));
		report.observe(&room, &current);
		assert_eq!(report.rows(true).1, json!({"bot/desk":true,"bots":true}));
		Ok(())
	}

	#[test]
	fn only_independent_repairs_are_offered_when_a_prerequisite_needs_work() {
		let cfg: Baseline = serde_json::from_value(json!({
			"owner": "pat",
			"rooms": [{"name":"work","policy":"private","members":["desk"]}],
			"bots": {
				"desk": {"state":"running","harness":"pi","permission":"full"},
				"other": {"state":"running","harness":"pi","permission":"full"}
			}
		}))
		.unwrap();
		let schedule = cfg.schedule(Scope::All).unwrap();
		let mut plan: Plan = schedule
			.layers
			.iter()
			.flatten()
			.map(|entry| (entry.clone(), Observation::new(None, vec![])))
			.collect();
		let project = |plan: &Plan| {
			let mut report = Report::default();
			report.target(&cfg, schedule.dependencies.clone()).unwrap();
			for (key, obs) in plan {
				report.observe(key, obs);
			}
			report.rows(true)
		};
		let change = |c| Observation::new(None, vec![c]);
		plan.insert(
			Step::Room("work".into()),
			change(Change::Manage {
				policy: "private".into(),
				source: Management::Create,
			}),
		);
		plan.insert(Step::Seat("desk".into(), "work".into()), change(Change::Seat));
		plan.insert(Step::Agent("other".into()), change(Change::Start));
		assert_eq!(
			project(&plan).1,
			json!({"rooms":true,"room/work":true,"bot/other":true})
		);
		let (rows, _) = project(&plan);
		assert_eq!(rows["bot/desk"]["needs"], json!(["room/work"]));
		assert_eq!(rows["bot/desk"]["messages"], json!(["#work: Grant membership"]));
		plan.remove(&Step::Room("work".into()));
		let (partial, _) = project(&plan);
		assert_eq!(partial["bot/desk"]["status"], "unchecked");
		assert_eq!(partial["bot/desk"]["needs"], json!([]));
		assert_eq!(project(&plan).1, json!({"bot/other":true}));
		plan.insert(Step::Room("work".into()), Observation::new(None, vec![]));
		assert_eq!(
			project(&plan).1,
			json!({"bots":true,"bot/desk":true,"bot/other":true,"memberships":true,"seat/desk/work":true})
		);
		for key in [Step::Session("desk".into()), Step::Seat("desk".into(), "work".into())] {
			let check = plan.remove(&key).unwrap();
			let (rows, offers) = project(&plan);
			assert_eq!(rows["bot/desk"]["status"], "unchecked");
			assert_eq!(offers, json!({"bot/other":true}));
			plan.insert(key, check);
		}
	}
}
