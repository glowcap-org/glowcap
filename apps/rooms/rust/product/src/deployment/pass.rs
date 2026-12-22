//! One graph drives observation, mutation and verification. Only a
//! successful resource can supply a live handle to its dependants.
use super::*;
use futures_util::{StreamExt, stream};
use resources::{Graph, Resource};
use std::collections::BTreeMap;

#[derive(Default)]
struct Handles {
	shared: Option<Space>,
	rooms: BTreeMap<String, rooms::Target>,
}
enum Output {
	Owner(Option<Space>, bool),
	Room(String, Option<rooms::Target>),
	Done,
}
impl Resource<'_> {
	fn remedy(&self) -> &'static str {
		match self {
			Self::Shared => "Check deployment status, home directory and existing grants.",
			Self::ManagedRoom(_) => "Check the room identity and manager seat before retrying.",
			Self::Membership(..) => "Check the existing bot session and the room manager.",
			Self::Bot(_) => "Check bots status and the member session. Let active turns finish before restarting.",
			Self::Retire(_) => "Inspect active work before stopping this bot.",
		}
	}
	async fn reconcile(&self, d: &Deployment<'_>, handles: &Handles, apply: bool) -> Result<(Output, Vec<String>)> {
		let mut changes = vec![];
		let shared = handles.shared.as_ref();
		let output = match self {
			Self::Shared => {
				let (owner, trace) = bounded(d.owner(apply, &mut changes)).await?;
				Output::Owner(owner, trace)
			}
			Self::ManagedRoom(room) => {
				let target = if let Some(w) = shared {
					bounded(rooms::target(d.root, d.rt, w, room, apply, &mut changes)).await?
				} else {
					changes.push(format!("manage #{} as {} after registration", room.name, room.policy));
					None
				};
				Output::Room(room.name.clone(), target)
			}
			Self::Membership(name, room) => {
				let target = handles
					.rooms
					.get(&room.name)
					.ok_or("repair the room before granting membership")?;
				let bot = d
					.member_session(name, shared, true)
					.await?
					.ok_or("start the bot session first")?;
				if bounded(rooms::join(d.rt, &bot, &room.name, target, apply)).await? {
					changes.push(format!("grant {name} membership in #{}", room.name))
				}
				Output::Done
			}
			Self::Bot(bot) => {
				d.member(bot, shared, &handles.rooms, apply, &mut changes).await?;
				Output::Done
			}
			Self::Retire(name) => {
				members::retire(d.root, name, apply, &mut changes).await?;
				Output::Done
			}
		};
		Ok((output, changes))
	}
}

impl Deployment<'_> {
	pub(super) async fn pass(&self, graph: &Graph<'_>, phase: Phase, report: &mut Run<'_>) {
		let mut handles = Handles::default();
		let mut unavailable = BTreeSet::new();
		for layer in &graph.layers {
			let mut ready = Vec::new();
			for entry in layer {
				if let Some(dep) = entry.needs.iter().find(|key| unavailable.contains(*key)) {
					report.event(phase, &entry.key, "skipped", &format!("Requires {dep}"));
					unavailable.insert(entry.key.clone());
					continue;
				}
				let planned = report.planned(&entry.key);
				let effective = if phase == Phase::Apply && !planned {
					// Unchanged dependencies must still supply fresh handles. Never
					// mutate a prerequisite that was absent from the approved plan.
					if matches!(entry.resource, Resource::Bot(_) | Resource::Retire(_)) {
						continue;
					}
					Phase::Verify
				} else {
					phase
				};
				ready.push((entry, effective));
			}
			// The shared workspace has one revision. Commit serially and persist
			// the next key before dispatch. Only independent reads can overlap.
			let mut pending = Vec::new();
			for batch in ready.chunks(if phase == Phase::Apply { 1 } else { ready.len().max(1) }) {
				let (entry, effective) = batch[0];
				if phase == Phase::Apply && !report.boundary((effective == Phase::Apply).then_some(entry.key.as_str()))
				{
					return;
				}
				if phase == Phase::Apply || matches!(entry.resource, Resource::Shared) {
					report.event(
						effective,
						&entry.key,
						if effective == Phase::Apply {
							"reconciling"
						} else {
							"checking"
						},
						"",
					);
				}
				let handles = &handles;
				let mut work = stream::iter(batch.iter().copied())
					.map(|(entry, effective)| async move {
						(
							entry,
							effective,
							entry.resource.reconcile(self, handles, effective == Phase::Apply).await,
						)
					})
					.buffered(4);
				while let Some((entry, effective, result)) = work.next().await {
					let key = &entry.key;
					match result {
						Ok((output, changes)) => {
							report.record(effective, key, changes);
							pending.push(output);
						}
						Err(error) => {
							report.fail(effective, key, error.as_ref(), entry.resource.remedy());
							unavailable.insert(key.clone());
						}
					}
				}
			}
			for output in pending {
				match output {
					Output::Owner(owner, trace) => {
						handles.shared = owner;
						if trace {
							report.event(
								phase,
								"owner",
								"local",
								"Trace is available on the host with deployment trace",
							);
						}
					}
					Output::Room(name, Some(target)) => {
						handles.rooms.insert(name, target);
					}
					_ => {}
				}
			}
		}
	}
}
