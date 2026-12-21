//! The closed resource schema. Registration is pure. A bot owns its session
//! from preparation through seat acquisition and agent startup, so that an
//! agent cannot run between those operations.
use super::*;
use crate::reconcile::registry::{Entry, Registry};
use std::collections::BTreeMap;

pub(super) enum Resource<'a> {
	Shared,
	ManagedRoom(&'a Room),
	Bot(Bot<'a>),
	Membership(&'a str, &'a Room),
	Retire(&'a str),
}
pub(super) struct Bot<'a> {
	pub name: &'a str,
	pub seats: Vec<&'a Room>,
	pub operator: Option<&'a str>,
}
pub(super) struct Graph<'a> {
	pub layers: Vec<Vec<Entry<Resource<'a>>>>,
	pub dependencies: BTreeMap<String, Vec<String>>,
}
impl Baseline {
	pub(super) fn register(&self, node: Option<&str>) -> Result<Graph<'_>> {
		self.validate()?;
		let mut registry = Registry::new();
		let mut live = vec!["owner".to_owned()];
		registry.register("owner".into(), vec![], Resource::Shared)?;
		for room in &self.rooms {
			let key = format!("room/{}", room.name);
			registry.register(key.clone(), vec!["owner".into()], Resource::ManagedRoom(room))?;
			live.push(key);
		}
		if let Some(key) = node
			&& let Some(pair) = key.strip_prefix("membership/")
		{
			let (bot, name) = pair.split_once('/').ok_or("expected membership/BOT/ROOM")?;
			let (bot, _) = self.bots.get_key_value(bot).ok_or("unknown bot")?;
			let room = self
				.rooms
				.iter()
				.find(|r| r.name == name && r.members.includes(bot))
				.ok_or("membership is not registered")?;
			registry.register(
				key.to_owned(),
				vec!["owner".into(), format!("room/{name}")],
				Resource::Membership(bot, room),
			)?;
		}
		for name in self.bots.keys() {
			let key = format!("bot/{name}");
			let seats: Vec<_> = self.rooms.iter().filter(|r| r.members.includes(name)).collect();
			let mut needs = vec!["owner".into()];
			needs.extend(seats.iter().map(|r| format!("room/{}", r.name)));
			let operator = self.operate_bots.then_some(self.owner.as_str());
			registry.register(key.clone(), needs, Resource::Bot(Bot { name, seats, operator }))?;
			live.push(key);
		}
		for name in &self.retire {
			registry.register(format!("retire/{name}"), live.clone(), Resource::Retire(name))?;
		}
		// The operator always sees the full target, even during a scoped repair.
		let dependencies = registry
			.entries()
			.filter(|e| {
				matches!(
					e.resource,
					Resource::Shared | Resource::ManagedRoom(_) | Resource::Bot(_)
				)
			})
			.map(|e| (e.key.clone(), e.needs.clone()))
			.collect();
		let layers = registry.compile(|key| {
			node.is_none_or(|n| {
				if n.starts_with("membership/") {
					n == key
				} else {
					intent::contains(n, key)
				}
			})
		})?;
		if layers.is_empty() && !matches!(node, Some("rooms" | "bots")) {
			return Err("unknown deployment resource".into());
		}
		Ok(Graph { layers, dependencies })
	}
}
