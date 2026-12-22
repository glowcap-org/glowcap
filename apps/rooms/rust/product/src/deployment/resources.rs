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
pub(super) type Dependencies = BTreeMap<String, Vec<String>>;
pub(super) struct Entry<'a> {
	pub key: String,
	pub needs: Vec<String>,
	pub resource: Resource<'a>,
}
pub(super) type Layer<'a> = Vec<Entry<'a>>;
pub(super) struct Schedule<'a> {
	pub layers: Vec<Layer<'a>>,
	pub dependencies: Dependencies,
}
pub fn group(key: &str) -> String {
	if let Some(name) = key.strip_prefix("session/").or_else(|| key.strip_prefix("seat/")) {
		return format!("bot/{}", name.split('/').next().unwrap_or_default());
	}
	key.to_owned()
}
impl<'a> Entry<'a> {
	fn new(key: String, needs: Vec<String>, resource: Resource<'a>) -> Self {
		Self { key, needs, resource }
	}
}

impl Baseline {
	pub(super) fn schedule(&self, node: Option<&str>) -> Result<Schedule<'_>> {
		self.validate()?;
		let selected = |key: &str| node.is_none_or(|scope| intent::contains(scope, key));
		let seat = node
			.and_then(|key| key.strip_prefix("seat/"))
			.and_then(|pair| pair.split_once('/'));
		let rooms: BTreeMap<_, _> = self.rooms.iter().map(|r| (format!("room/{}", r.name), r)).collect();
		let mut required = BTreeSet::new();
		let mut dependencies = Dependencies::from([("owner".into(), vec![])]);
		for key in rooms.keys() {
			dependencies.insert(key.clone(), vec!["owner".into()]);
			if selected(key) {
				required.insert(key);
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
			let bot = format!("bot/{name}");
			let start = selected(&bot);
			let mut edges = vec!["owner".into()];
			let mut needs = vec![];
			for (key, room) in &rooms {
				if !room.members.includes(name) {
					continue;
				}
				edges.push(key.clone());
				if start || seat == Some((name.as_str(), room.name.as_str())) {
					required.insert(key);
					let id = format!("seat/{name}/{}", room.name);
					needs.push(id.clone());
					seats.push(Entry::new(
						id,
						vec![format!("session/{name}"), key.clone()],
						Resource::Seat(name, room),
					));
				}
			}
			if start || !needs.is_empty() {
				let session = format!("session/{name}");
				sessions.push(Entry::new(
					session.clone(),
					vec!["owner".into()],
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
			.map(|key| Entry::new(key.clone(), vec!["owner".into()], Resource::ManagedRoom(rooms[key])))
			.collect();
		workspaces.extend(sessions);
		let mut owner = vec![];
		if selected("owner") || !workspaces.is_empty() {
			owner.push(Entry::new("owner".into(), vec![], Resource::Shared));
		} else if !matches!(node, Some("rooms" | "bots")) {
			return Err("unknown deployment resource".into());
		}

		// Only a full host apply can stop a bot, after live rows verify.
		let mut stops = vec![];
		if node.is_none() {
			for (name, member) in &self.bots {
				if member.running().is_none() {
					stops.push(Entry::new(
						format!("stop/{name}"),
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
