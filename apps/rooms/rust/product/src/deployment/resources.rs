//! A session must exist before a seat can be granted. Every required seat
//! must be verified before the agent can start. Selection walks upstream only.
use super::*;
use crate::reconcile::registry::{Entry, Registry};
use std::collections::BTreeMap;
pub(super) enum Resource<'a> {
	Shared,
	ManagedRoom(&'a Room),
	Session(&'a str),
	Seat(&'a str, &'a Room),
	Agent(&'a str),
	Retire(&'a str),
}
pub(super) struct Graph<'a> {
	pub layers: Vec<Vec<Entry<Resource<'a>>>>,
	pub dependencies: BTreeMap<String, Vec<String>>,
}
pub fn group(key: &str) -> String {
	if let Some(name) = key.strip_prefix("session/").or_else(|| key.strip_prefix("seat/")) {
		return format!("bot/{}", name.split('/').next().unwrap_or_default());
	}
	key.to_owned()
}
impl Baseline {
	pub(super) fn register(&self, node: Option<&str>) -> Result<Graph<'_>> {
		self.validate()?;
		let mut registry = Registry::new();
		let mut dependencies = BTreeMap::new();
		registry.register("owner".into(), vec![], Resource::Shared)?;
		dependencies.insert("owner".into(), vec![]);
		let mut live = vec!["owner".to_owned()];
		for r in &self.rooms {
			let key = format!("room/{}", r.name);
			let needs = vec!["owner".to_owned()];
			registry.register(key.clone(), needs.clone(), Resource::ManagedRoom(r))?;
			dependencies.insert(key.clone(), needs);
			live.push(key);
		}
		for (name, member) in &self.bots {
			if member.running().is_none() {
				continue;
			}
			let session = format!("session/{name}");
			registry.register(session.clone(), vec!["owner".into()], Resource::Session(name))?;
			let mut seats = vec![session.clone()];
			let mut needs = vec!["owner".to_owned()];
			for r in self.rooms.iter().filter(|r| r.members.includes(name)) {
				let seat = format!("seat/{name}/{}", r.name);
				let room = format!("room/{}", r.name);
				registry.register(
					seat.clone(),
					vec![session.clone(), room.clone()],
					Resource::Seat(name, r),
				)?;
				seats.push(seat);
				needs.push(room);
			}
			let key = format!("bot/{name}");
			registry.register(key.clone(), seats, Resource::Agent(name))?;
			dependencies.insert(key.clone(), needs);
			live.push(key);
		}
		for (name, member) in &self.bots {
			if member.running().is_some() {
				continue;
			}
			registry.register(format!("retire/{name}"), live.clone(), Resource::Retire(name))?;
		}
		let layers = registry
			.compile(|key| node.is_none_or(|n| intent::contains(n, key) || n.starts_with("seat/") && n == key))?;
		if layers.is_empty() && !matches!(node, Some("rooms" | "bots")) {
			return Err("unknown deployment resource".into());
		}
		Ok(Graph { layers, dependencies })
	}
}
