//! A session must exist before a seat can be granted. Every required seat
//! must be verified before the agent can start. Selection walks upstream only.
use super::*;
use std::collections::BTreeMap;
/// Only running members can have a session or agent in a schedule.
#[derive(Clone, Copy)]
pub struct Bot<'a> {
	pub name: &'a str,
	pub spec: &'a profile::Bot,
}
impl Baseline {
	pub fn bot<'a>(&'a self, name: &'a str) -> Result<Bot<'a>> {
		let spec = self
			.bots
			.get(name)
			.and_then(Member::running)
			.ok_or("expected a running bot")?;
		Ok(Bot { name, spec })
	}
}
/// Internal identity survives planning, approval and verification. Only the
/// host and page protocols use slash-separated names.
#[derive(Clone, Debug, Eq, PartialEq, Ord, PartialOrd)]
pub enum Step {
	Deployment,
	Owner,
	Room(Name),
	Session(Name),
	Seat(Name, Name),
	Agent(Name),
	Stop(Name),
}
type Name = std::sync::Arc<str>;
/// A room grant selects a seat directly. It never expands to the bot
/// or the other seats that a bot repair would include.
pub enum Scope<'a> {
	All,
	Row(&'a str),
	Seat(&'a str, &'a str),
}
impl<'a> Scope<'a> {
	pub fn host(node: Option<&'a str>) -> Self {
		match node {
			None => Self::All,
			Some(node) => match node.strip_prefix("seat/").and_then(|s| s.split_once('/')) {
				Some((bot, room)) => Self::Seat(bot, room),
				None => Self::Row(node),
			},
		}
	}
}
impl Step {
	pub fn selected(&self, scope: &str) -> bool {
		match self {
			Self::Owner => scope == "owner",
			Self::Room(name) => scope == "rooms" || scope.strip_prefix("room/") == Some(name),
			Self::Session(name) | Self::Seat(name, _) | Self::Agent(name) => {
				scope == "bots" || scope.strip_prefix("bot/") == Some(name)
			}
			Self::Deployment | Self::Stop(_) => false,
		}
	}
}
impl std::fmt::Display for Step {
	fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
		match self {
			Self::Deployment => f.write_str("deployment"),
			Self::Owner => f.write_str("owner"),
			Self::Room(room) => write!(f, "room/{room}"),
			Self::Session(bot) => write!(f, "session/{bot}"),
			Self::Seat(bot, room) => write!(f, "seat/{bot}/{room}"),
			Self::Agent(bot) => write!(f, "bot/{bot}"),
			Self::Stop(bot) => write!(f, "stop/{bot}"),
		}
	}
}
impl serde::Serialize for Step {
	fn serialize<S: serde::Serializer>(&self, serializer: S) -> std::result::Result<S::Ok, S::Error> {
		serializer.collect_str(self)
	}
}
pub type Dependencies = BTreeMap<Step, Vec<Step>>;
pub type Layer = Vec<Step>;
pub struct Schedule {
	pub layers: [Layer; 5],
	pub dependencies: Dependencies,
}
impl Step {
	/// Stop at the first missing prerequisite. A seat borrows its two
	/// names from the step. An agent uses the same rooms as its review.
	pub fn blocked_by(&self, rows: &Dependencies, ready: impl Fn(&Step) -> bool) -> Option<Step> {
		match self {
			Self::Deployment | Self::Owner => None,
			Self::Session(_) | Self::Room(_) => (!ready(&Self::Owner)).then_some(Self::Owner),
			Self::Seat(bot, room) => [Self::Session(bot.clone()), Self::Room(room.clone())]
				.into_iter()
				.find(|step| !ready(step)),
			Self::Agent(bot) => std::iter::once(Self::Session(bot.clone()))
				.chain(rows[self].iter().filter_map(|key| match key {
					Self::Room(room) => Some(Self::Seat(bot.clone(), room.clone())),
					_ => None,
				}))
				.find(|step| !ready(step)),
			Self::Stop(_) => rows.keys().find(|key| !ready(key)).cloned(),
		}
	}
}

impl Baseline {
	pub fn schedule(&self, scope: Scope<'_>) -> Result<Schedule> {
		self.validate()?;
		let selected = |key: &Step| match scope {
			Scope::All => true,
			Scope::Row(node) => key.selected(node),
			Scope::Seat(..) => false,
		};
		let rooms: BTreeMap<_, _> = self.rooms.iter().map(|r| (Name::from(r.name.as_str()), r)).collect();
		let mut required = BTreeSet::new();
		let mut dependencies = Dependencies::from([(Step::Owner, vec![])]);
		for name in rooms.keys() {
			let key = Step::Room(name.clone());
			dependencies.insert(key.clone(), vec![Step::Owner]);
			if selected(&key) {
				required.insert(name);
			}
		}

		// The view describes the entire target. Expand only selected rows
		// into executable steps, using the same room edges for both.
		let mut sessions = vec![];
		let mut seats = vec![];
		let mut agents = vec![];
		let mut stops = vec![];
		for (name, member) in &self.bots {
			let id = Name::from(name.as_str());
			if member.running().is_none() {
				// Only a full host apply may stop bots, after live rows verify.
				if matches!(scope, Scope::All) {
					stops.push(Step::Stop(id));
				}
				continue;
			}
			let bot = Step::Agent(id.clone());
			let start = selected(&bot);
			let mut edges = vec![Step::Owner];
			let mut session = start;
			for (key, room) in &rooms {
				if !room.members.includes(name) {
					continue;
				}
				edges.push(Step::Room(key.clone()));
				if start || matches!(scope, Scope::Seat(bot,r) if bot == name && r == room.name) {
					session = true;
					required.insert(key);
					seats.push(Step::Seat(id.clone(), key.clone()));
				}
			}
			if session {
				sessions.push(Step::Session(id));
			}
			if start {
				agents.push(bot.clone());
			}
			dependencies.insert(bot, edges);
		}
		let mut work = required.into_iter().cloned().map(Step::Room).collect::<Layer>();
		work.extend(sessions);
		let mut owner = vec![];
		if selected(&Step::Owner) || !work.is_empty() {
			owner.push(Step::Owner);
		} else if !matches!(scope, Scope::Row("rooms" | "bots")) {
			return Err("unknown deployment resource".into());
		}
		Ok(Schedule {
			layers: [owner, work, seats, agents, stops],
			dependencies,
		})
	}
}
