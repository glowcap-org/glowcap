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
	Operation(Name, Name),
	Control(Name, Name),
	Room(Name),
	Session(Name),
	Seat(Name, Name),
	Agent(Name),
	Stop(Name),
}
type Name = std::sync::Arc<str>;
pub type Dependencies = BTreeMap<Step, Vec<Step>>;
pub type Layer = Vec<Step>;
pub struct Schedule {
	pub layers: [Layer; 8],
	pub dependencies: Dependencies,
}
impl Step {
	fn session(key: &str) -> Self {
		if key == SHARED {
			Self::Owner
		} else {
			Self::Session(key.into())
		}
	}
	pub fn blocked_by(&self, rows: &Dependencies, ready: impl Fn(&Step) -> bool) -> Option<Step> {
		if matches!(self, Self::Stop(_)) {
			return rows.keys().find(|key| !ready(key)).cloned();
		}
		rows.get(self)?.iter().find(|key| !ready(key)).cloned()
	}
	// Authority is installed after its recipient exists. Bot controls
	// also need the live agent, which starts only after all its seats.
	fn layer(&self) -> usize {
		match self {
			Self::Owner => 0,
			Self::Session(_) => 1,
			Self::Operation(..) => 2,
			Self::Room(_) => 3,
			Self::Seat(..) => 4,
			Self::Agent(_) => 5,
			Self::Control(..) => 6,
			Self::Deployment | Self::Stop(_) => unreachable!(),
		}
	}
}

impl Baseline {
	pub fn schedule(&self, scope: &Scope) -> Result<Schedule> {
		self.validate()?;
		let mut dependencies = Dependencies::from([(Step::Owner, vec![])]);
		let mut stops = vec![];
		for op in &self.operations {
			dependencies.insert(
				Step::Operation(op.session.as_str().into(), op.capability.as_str().into()),
				vec![Step::session(&op.session)],
			);
		}
		// All seats in a room share one allocation for its name.
		let rooms: Vec<(Name, &Room)> = self.rooms.iter().map(|r| (r.name.as_str().into(), r)).collect();
		for (name, room) in &rooms {
			dependencies.insert(Step::Room(name.clone()), vec![Step::session(&room.manager)]);
			if matches!(&room.members, Members::Named(names) if names.iter().any(|n| n == SHARED)) {
				dependencies.insert(
					Step::Seat(SHARED.into(), name.clone()),
					vec![Step::Owner, Step::Room(name.clone())],
				);
			}
		}
		for (name, member) in &self.bots {
			let id: Name = name.as_str().into();
			let Some(spec) = member.running() else {
				if matches!(scope, Scope::All) {
					stops.push(Step::Stop(id));
				}
				continue;
			};
			let session = Step::Session(id.clone());
			dependencies.insert(session.clone(), vec![Step::Owner]);
			let mut edges = vec![session.clone()];
			for (room_id, room) in &rooms {
				if room.manager == *name {
					edges.push(Step::Room(room_id.clone()));
				} else if room.members.includes(name) {
					let seat = Step::Seat(id.clone(), room_id.clone());
					dependencies.insert(seat.clone(), vec![session.clone(), Step::Room(room_id.clone())]);
					edges.push(seat);
				}
			}
			let agent = Step::Agent(id.clone());
			for recipient in &spec.operators {
				dependencies.insert(
					Step::Control(id.clone(), recipient.as_str().into()),
					vec![agent.clone(), Step::session(recipient)],
				);
			}
			dependencies.insert(agent, edges);
		}

		let mut layers: [Layer; 8] = Default::default();
		if matches!(scope, Scope::All) {
			// The periodic survey already has every step in order.
			for key in dependencies.keys() {
				layers[key.layer()].push(key.clone());
			}
			layers[7] = stops;
		} else {
			// Inspect prerequisites without expanding the authority to change them.
			let mut pending = match scope {
				Scope::One(step) => vec![dependencies.get_key_value(step).ok_or("unknown deployment resource")?.0],
				_ => dependencies.keys().filter(|step| scope.includes(step)).collect(),
			};
			let mut selected = BTreeSet::new();
			while let Some(key) = pending.pop() {
				if selected.insert(key) {
					pending.extend(&dependencies[key]);
				}
			}
			for key in selected {
				layers[key.layer()].push(key.clone());
			}
		}
		Ok(Schedule { layers, dependencies })
	}
}

#[cfg(test)]
mod tests {
	use super::*;
	use serde_json::json;
	fn target() -> Baseline {
		serde_json::from_value(json!({
			"owner":"pat",
			"operations":[{"session":"desk","capability":"diagnostics"}],
			"rooms":[{"name":"work","manager":"desk","policy":"private","members":["@shared","reader"]}],
			"bots":{
				"desk":{"state":"running","harness":"pi","permission":"full","nickname":"scout","operators":["@shared","reader"]},
				"reader":{"state":"running","harness":"claude","permission":"safe"},
				"off":{"state":"stopped"}
			}
		}))
		.unwrap()
	}

	#[test]
	fn a_session_can_manage_without_starting_an_agent_or_acquiring_other_links() {
		let cfg = target();
		let keys = |node| {
			cfg.schedule(&Scope::parse(node).unwrap())
				.unwrap()
				.layers
				.into_iter()
				.flatten()
				.map(|key| key.to_string())
				.collect::<Vec<_>>()
		};
		assert_eq!(keys("session/desk"), ["owner", "session/desk"]);
		assert_eq!(keys("room/work"), ["owner", "session/desk", "room/work"]);
		assert_eq!(
			keys("seat/@shared/work"),
			["owner", "session/desk", "room/work", "seat/@shared/work"]
		);
		assert_eq!(
			keys("operation/desk/diagnostics"),
			["owner", "session/desk", "operation/desk/diagnostics"]
		);
		assert_eq!(
			keys("control/desk/reader"),
			[
				"owner",
				"session/desk",
				"session/reader",
				"room/work",
				"bot/desk",
				"control/desk/reader"
			]
		);
		assert!(cfg.schedule(&Scope::parse("control/desk/scout").unwrap()).is_err());
		let plan = cfg.schedule(&Scope::All).unwrap();
		for (step, deps) in &plan.dependencies {
			assert!(deps.iter().all(|dep| step.layer() > dep.layer()));
			assert!(matches!(Scope::parse(&step.to_string()), Ok(Scope::One(ref key)) if key == step));
		}
	}
	#[test]
	fn reject_ambiguous_or_unavailable_holders_before_observing_anything() {
		let cfg = serde_json::to_value(target()).unwrap();
		for (path, invalid) in [
			("/operations/0/session", json!("scout")),
			("/operations/0/capability", json!("everything")),
			("/rooms/0/manager", json!("off")),
			("/rooms/0/members", json!(["desk"])),
			("/bots/desk/operators", json!(["reader", "reader"])),
			("/bots/desk/operators", json!(["desk"])),
			("/bots/desk/operators", json!(["pat"])),
			("/operations", json!([cfg["operations"][0], cfg["operations"][0]])),
		] {
			let mut bad = cfg.clone();
			*bad.pointer_mut(path).unwrap() = invalid;
			assert!(
				serde_json::from_value::<Baseline>(bad).unwrap().validate().is_err(),
				"{path}"
			);
		}
	}
}
