//! A session must exist before a seat can be granted. Every required seat
//! must be verified before the agent can start. Selection walks upstream only.
use super::*;
use std::collections::BTreeMap;
/// Only running members can have a session or agent in a schedule.
#[derive(Clone, Copy)]
pub(super) struct Bot<'a> {
	pub name: &'a str,
	pub spec: &'a profile::Bot,
}
pub(super) enum Resource<'a> {
	Shared,
	ManagedRoom(&'a Room),
	Session(Bot<'a>),
	Seat(&'a str, &'a Room),
	Agent(Bot<'a>),
	Stop(&'a str),
}
/// Internal identity survives planning, approval and verification. Only the
/// host and page protocols use slash-separated names.
#[derive(Clone, Debug, Eq, PartialEq, Ord, PartialOrd)]
pub(super) enum Step {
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
pub(super) enum Scope<'a> {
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
pub(super) type Dependencies = BTreeMap<Step, Vec<Step>>;
pub(super) struct Entry<'a> {
	pub key: Step,
	pub needs: Vec<Step>,
	pub resource: Resource<'a>,
}
pub(super) type Layer<'a> = Vec<Entry<'a>>;
pub(super) struct Schedule<'a> {
	pub layers: Vec<Layer<'a>>,
	pub dependencies: Dependencies,
}
impl<'a> Entry<'a> {
	fn new(key: Step, needs: Vec<Step>, resource: Resource<'a>) -> Self {
		Self { key, needs, resource }
	}
}

impl Baseline {
	pub(super) fn schedule(&self, scope: Scope<'_>) -> Result<Schedule<'_>> {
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
		for (name, member) in &self.bots {
			let Some(spec) = member.running() else {
				continue;
			};
			let target = Bot { name, spec };
			let id = Name::from(name.as_str());
			let bot = Step::Agent(id.clone());
			let session = Step::Session(id.clone());
			let start = selected(&bot);
			let mut edges = vec![Step::Owner];
			let mut needs = vec![];
			for (key, room) in &rooms {
				if !room.members.includes(name) {
					continue;
				}
				let managed = Step::Room(key.clone());
				edges.push(managed.clone());
				if start || matches!(scope, Scope::Seat(bot,r) if bot == name && r == room.name) {
					required.insert(key);
					let seat = Step::Seat(id.clone(), key.clone());
					needs.push(seat.clone());
					seats.push(Entry::new(
						seat,
						vec![session.clone(), managed],
						Resource::Seat(name, room),
					));
				}
			}
			if start || !needs.is_empty() {
				sessions.push(Entry::new(
					session.clone(),
					vec![Step::Owner],
					Resource::Session(target),
				));
				if start {
					needs.push(session);
					agents.push(Entry::new(bot.clone(), needs, Resource::Agent(target)));
				}
			}
			dependencies.insert(bot, edges);
		}
		let mut workspaces: Layer<'_> = required
			.into_iter()
			.map(|key| {
				Entry::new(
					Step::Room(key.clone()),
					vec![Step::Owner],
					Resource::ManagedRoom(rooms[key]),
				)
			})
			.collect();
		workspaces.extend(sessions);
		let mut owner = vec![];
		if selected(&Step::Owner) || !workspaces.is_empty() {
			owner.push(Entry::new(Step::Owner, vec![], Resource::Shared));
		} else if !matches!(scope, Scope::Row("rooms" | "bots")) {
			return Err("unknown deployment resource".into());
		}

		// Only a full host apply can stop a bot, after live rows verify.
		let mut stops = vec![];
		if matches!(scope, Scope::All) {
			for (name, member) in &self.bots {
				if member.running().is_none() {
					stops.push(Entry::new(
						Step::Stop(name.as_str().into()),
						dependencies.keys().cloned().collect(),
						Resource::Stop(name),
					));
				}
			}
		}
		Ok(Schedule {
			layers: vec![owner, workspaces, seats, agents, stops],
			dependencies,
		})
	}
}
