//! One condition per resource, replaced on observation. A pending action
//! has a private identity. Only its human description enters a report.
use super::{Baseline, Change, Fault, Observation, Result, intent, resources};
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
pub(super) enum Publication<'a> {
	Review,
	Detail,
	Applying { request: &'a str, node: &'a str },
	Closed,
}

#[derive(Default)]
pub(super) struct Report {
	target: Value,
	dependencies: resources::Dependencies,
	generation: Option<String>,
	conditions: BTreeMap<String, Condition>,
	pub failed: bool,
}
impl Report {
	pub fn target(&mut self, cfg: &Baseline, dependencies: resources::Dependencies) -> Result<&str> {
		self.target = serde_json::to_value(cfg)?;
		self.dependencies = dependencies;
		Ok(self.generation.insert(cfg.generation()?))
	}
	pub fn observe(&mut self, key: &str, obs: &Observation) {
		let status = if obs.changes.is_empty() {
			State::Current
		} else {
			State::Pending
		};
		self.conditions.insert(
			key.into(),
			Condition {
				status,
				messages: obs.changes.iter().map(Change::message).collect(),
			},
		);
	}
	pub fn skip(&mut self, key: &str, prerequisite: &str) {
		self.failed = true;
		self.conditions.insert(
			key.into(),
			Condition {
				status: State::Skipped,
				messages: vec![format!("Requires {prerequisite}")],
			},
		);
	}
	pub fn block(&mut self, key: &str, reason: String) {
		self.failed = true;
		self.conditions.insert(
			key.into(),
			Condition {
				status: State::Failed,
				messages: vec![reason],
			},
		);
	}
	/// Record why `key` stopped. The page shows a sentence this module wrote.
	/// Any other cause goes to the controller's output, which the page names.
	pub fn fail(&mut self, uncertain: bool, key: &str, error: &Fault, action: &str) {
		self.failed = true;
		let fits = |sentence: &&str| sentence.len() <= MAX_SHOWN && !sentence.chars().any(char::is_control);
		let safe = error.shown().filter(fits).unwrap_or_else(|| {
			eprintln!("{key}: {error}");
			"Request refused. The deployment controller's output has the cause"
		});
		self.conditions.insert(
			key.into(),
			Condition {
				status: if uncertain { State::Unknown } else { State::Failed },
				messages: vec![format!("{}. {action}", safe.trim_end_matches('.'))],
			},
		);
	}
	pub fn working(&mut self, key: &str) -> Result<()> {
		self.conditions.get_mut(key).ok_or("missing observation")?.status = State::Working;
		Ok(())
	}
	pub fn converged(&self) -> bool {
		!self.failed && self.conditions.values().all(|c| c.status == State::Current)
	}
	pub fn view(&self, revision: &str, publication: Publication<'_>) -> Value {
		let active = match publication {
			Publication::Applying { request, node } => json!({"request":request,"node":node}),
			_ => Value::Null,
		};
		let review = matches!(publication, Publication::Review) && !self.conditions.contains_key("deployment");
		let (conditions, offers) = if matches!(publication, Publication::Detail) {
			(json!(self.conditions), json!({}))
		} else {
			self.rows(review)
		};
		let done = active.is_null();
		let current = done && self.converged();
		let summary = if !done {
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
/// Public rows fold internal session and membership checks into the bot
/// they belong to. Offers and the explanation for a blocked row come from
/// this same snapshot. A partial observation can never claim a healthy bot.
#[derive(Default, serde::Serialize)]
struct Row<'a> {
	status: State,
	messages: Vec<std::borrow::Cow<'a, str>>,
	needs: Vec<&'a str>,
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
	fn rows(&self, review: bool) -> (Value, Value) {
		let mut rows = BTreeMap::new();
		let mut offers = serde_json::Map::new();
		let mut blocked = vec![];
		for (key, deps) in &self.dependencies {
			let mut row = Row::default();
			let bot = key.strip_prefix("bot/");
			if let Some(name) = bot {
				row.add(self.conditions.get(&format!("session/{name}")), None);
			}
			for dep in deps {
				if !self
					.conditions
					.get(dep)
					.is_some_and(|c| matches!(c.status, State::Current | State::Skipped))
				{
					row.needs.push(dep.as_str());
				}
				if let (Some(name), Some(room)) = (bot, dep.strip_prefix("room/")) {
					row.rooms.push(room);
					row.add(self.conditions.get(&format!("seat/{name}/{room}")), Some(room));
				}
			}
			row.add(self.conditions.get(key), None);
			if !row.needs.is_empty() || !matches!(row.status, State::Current | State::Pending) {
				blocked.push(key);
			} else if review && row.status == State::Pending {
				offers.insert(key.clone(), Value::Bool(true));
			}
			rows.insert(key, row);
		}
		for section in ["rooms", "bots"] {
			if !blocked.iter().any(|key| intent::contains(section, key))
				&& offers.keys().any(|key| intent::contains(section, key))
			{
				offers.insert(section.into(), Value::Bool(true));
			}
		}
		for (key, condition) in &self.conditions {
			if key == "deployment" || key.starts_with("stop/") {
				let mut row = Row::default();
				if key.starts_with("stop/") && condition.status == State::Skipped {
					row.messages
						.push("Verify the running members before stopping this bot.".into());
				}
				row.add(Some(condition), None);
				rows.insert(key, row);
			}
		}
		(json!(rows), Value::Object(offers))
	}
}
pub(super) fn print(report: &Value) {
	if let Some(conditions) = report["conditions"].as_object() {
		for (key, c) in conditions {
			let state = c["status"].as_str().unwrap_or_default();
			let messages = c["messages"]
				.as_array()
				.into_iter()
				.flatten()
				.filter_map(Value::as_str)
				.collect::<Vec<_>>()
				.join(". ");
			eprintln!("{state:>10}  {key}  {messages}");
		}
	}
	if let Some(summary) = report["summary"].as_str() {
		eprintln!("{summary}")
	}
}

#[cfg(test)]
mod tests {
	use super::super::actions::{Management, Plan};
	use super::*;
	#[test]
	fn the_page_reads_the_controller_projection() -> Result<()> {
		let expected: Value = serde_json::from_str(include_str!("../../../../test/operator/deployment.json"))?;
		let cfg: Baseline = serde_json::from_value(expected["target"].clone())?;
		let mut report = Report::default();
		report.target(&cfg, cfg.schedule(None)?.dependencies)?;
		for key in ["owner", "session/desk", "bot/desk"] {
			report.observe(key, &Observation::new(None, vec![]));
		}
		report.fail(
			true,
			"room/desk",
			&Fault::from("Room creation unconfirmed"),
			"Check the room.",
		);
		report.observe("seat/desk/desk", &Observation::new(None, vec![Change::Seat]));
		let view = report.view("review", Publication::Review);
		for (key, value) in expected.as_object().unwrap() {
			assert_eq!(view[key], *value, "{key}");
		}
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
		let schedule = cfg.schedule(None).unwrap();
		let mut plan: Plan = schedule
			.layers
			.iter()
			.flatten()
			.map(|entry| (entry.key.clone(), Observation::new(None, vec![])))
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
			"room/work".into(),
			change(Change::Manage {
				policy: "private".into(),
				source: Management::Create,
			}),
		);
		plan.insert("seat/desk/work".into(), change(Change::Seat));
		plan.insert("bot/other".into(), change(Change::Start));
		assert_eq!(
			project(&plan).1,
			json!({"rooms":true,"room/work":true,"bot/other":true})
		);
		let (rows, _) = project(&plan);
		assert_eq!(rows["bot/desk"]["needs"], json!(["room/work"]));
		assert_eq!(rows["bot/desk"]["messages"], json!(["#work: Grant membership"]));
		plan.remove("room/work");
		assert_eq!(project(&plan).1, json!({"bot/other":true}));
		plan.insert("room/work".into(), Observation::new(None, vec![]));
		assert_eq!(project(&plan).1, json!({"bots":true,"bot/desk":true,"bot/other":true}));
		for key in ["session/desk", "seat/desk/work"] {
			let check = plan.remove(key).unwrap();
			let (rows, offers) = project(&plan);
			assert_eq!(rows["bot/desk"]["status"], "unchecked");
			assert_eq!(offers, json!({"bot/other":true}));
			plan.insert(key.into(), check);
		}
	}
}
