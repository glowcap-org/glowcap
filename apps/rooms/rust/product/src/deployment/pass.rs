//! Observe independent resources together. Only the writer performs an
//! approved change, then reads it back before exposing it to dependants.
use super::*;
use controller::Caller;
use futures_util::{StreamExt, stream};
use resources::{Layer, Resource};
use std::collections::BTreeMap;

#[derive(Default)]
struct Handles {
	shared: Option<Shared>,
	rooms: BTreeMap<String, rooms::Target>,
	sessions: BTreeMap<String, rooms::Member>,
	survey: bool,
	restarting: BTreeSet<String>,
}
enum Output {
	Owner(Shared),
	Room(Option<rooms::Target>),
	Session(rooms::Member),
	Prepare(Box<members::Session>),
	None,
}
impl Handles {
	fn shared(&self) -> Result<&Shared> {
		self.shared.as_ref().ok_or("shared session unavailable".into())
	}
	fn joined(&self) -> Option<&Space> {
		self.shared.as_ref().filter(|s| s.joined).map(|s| &s.space)
	}
	fn owner(&self) -> Result<&Space> {
		self.joined()
			.ok_or("shared session has not joined its directory".into())
	}
	fn install(&mut self, resource: &Resource<'_>, output: Output) {
		match (resource, output) {
			(Resource::Shared, Output::Owner(w)) => self.shared = Some(w),
			(Resource::ManagedRoom(r), Output::Room(Some(target))) => {
				self.rooms.insert(r.name.clone(), target);
			}
			(Resource::Session(name), Output::Session(w)) => {
				self.sessions.insert((*name).into(), w);
			}
			(Resource::Session(name), Output::Prepare(p)) if p.restart() => {
				self.restarting.insert((*name).into());
			}
			_ => {}
		}
	}
}
impl Resource<'_> {
	fn remedy(&self) -> &'static str {
		match self {
			Self::Shared => "Check the shared session and its directory.",
			Self::ManagedRoom(_) => "Check the room identity and manager seat.",
			Self::Seat(..) => "Check the bot session and room manager.",
			Self::Session(_) | Self::Agent(_) => "Check the member session and active turns.",
			Self::Stop(_) => "Inspect active work before stopping this bot.",
		}
	}
	async fn observe(&self, d: &Deployment<'_>, h: &Handles, admission: bool) -> Result<(Observation, Output)> {
		let pending = |change| Observation::new(None, vec![change]);
		match self {
			Self::Shared => {
				let (w, obs) = bounded(d.owner()).await?;
				Ok((obs, Output::Owner(w)))
			}
			Self::ManagedRoom(r) => {
				let Some(w) = h.joined() else {
					return Ok((
						pending(Change::Manage {
							policy: r.policy.clone(),
							source: actions::Management::Create,
						}),
						Output::Room(None),
					));
				};
				let (target, obs) = bounded(rooms::observe(d.root, d.rt, w, r)).await?;
				Ok((obs, Output::Room(target)))
			}
			Self::Session(name) => {
				let authority = &h.shared()?.authority;
				if admission {
					let id = find(&d.root.join("bots").join(name), "member-session")
						.await?
						.ok_or("start the bot session first")?;
					let target = d.cfg.bots[*name].running().ok_or("inactive member")?.nickname(name);
					let (bot, previous) = members::inspect(d.rt, &id, authority, target, h.survey).await?;
					if previous.is_some() {
						return Err(registration_failure(target));
					}
					return Ok((Observation::new(Some(id), vec![]), Output::Session(bot)));
				}
				let mut prepared = members::observe(d, name, authority, h.survey).await?;
				let changes = prepared.change().into_iter().collect::<Vec<_>>();
				let id = prepared.running.clone();
				let output = if changes.is_empty() {
					Output::Session(prepared.client.take().ok_or("missing session")?)
				} else {
					Output::Prepare(Box::new(prepared))
				};
				Ok((Observation::new(id, changes), output))
			}
			Self::Seat(name, r) => {
				let missing = match (h.sessions.get(*name), h.rooms.get(&r.name)) {
					(Some(w), Some(target)) => bounded(w.missing(&r.name, target)).await?,
					_ => true,
				};
				Ok((
					Observation::new(None, if missing { vec![Change::Seat] } else { vec![] }),
					Output::None,
				))
			}
			Self::Agent(name) => {
				let mut changes = vec![];
				let agent = if h.restarting.contains(*name) {
					None
				} else {
					find(&d.root.join("bots").join(name), "bot").await?
				};
				if let Some(id) = &agent {
					members::verify_agent(id, d.cfg.bots[*name].running().ok_or("inactive member")?).await?;
				} else {
					changes.push(Change::Start)
				}
				if d.cfg.operate_bots {
					match (h.joined(), &agent) {
						(Some(w), Some(id)) => changes.extend(bounded(capabilities::bot(d.rt, w, id, None)).await?),
						_ => changes.push(Change::Control(None)),
					}
				}
				Ok((Observation::new(agent, changes), Output::None))
			}
			Self::Stop(name) => {
				let identity = members::running_processes(d.root, name).await?;
				let changes = if identity.is_some() { vec![Change::Stop] } else { vec![] };
				Ok((Observation::new(identity, changes), Output::None))
			}
		}
	}
	async fn perform(&self, d: &Deployment<'_>, h: &Handles, obs: &Observation, output: Output) -> Result<()> {
		match (self, output) {
			(Self::Shared, Output::Owner(w)) => bounded(d.update_owner(&w, obs)).await?,
			(Self::ManagedRoom(r), _) => bounded(rooms::perform(d.root, h.owner()?, r, obs)).await?,
			(Self::Session(name), Output::Prepare(prepared)) => {
				members::prepare(d, name, &h.shared()?.authority, *prepared).await?
			}
			(Self::Seat(name, r), _) => {
				let w = h.sessions.get(*name).ok_or("session missing")?;
				let target = h.rooms.get(&r.name).ok_or("room missing")?;
				bounded(rooms::join(d.rt, &w.space, &r.name, target)).await?;
			}
			(Self::Agent(name), _) => {
				if obs.changes.contains(&Change::Start) {
					host::bots(d.root, "up", &[name]).await?;
				}
				if let Some(change) = obs.changes.iter().find(|c| matches!(c, Change::Control(_))) {
					let id = find(&d.root.join("bots").join(name), "bot")
						.await?
						.ok_or("agent unavailable")?;
					if obs.identity.is_none() {
						members::verify_agent(&id, d.cfg.bots[*name].running().ok_or("inactive member")?).await?;
					}
					if obs.identity.as_ref().is_some_and(|prior| prior != &id) {
						return Err("agent was replaced".into());
					}
					bounded(capabilities::bot(d.rt, h.owner()?, &id, Some(change))).await?;
				}
			}
			(Self::Stop(name), _) => host::bots(d.root, "down", &[name]).await?,
			_ => return Err("no authorized resource handler".into()),
		}
		Ok(())
	}
}
impl Deployment<'_> {
	pub async fn reconcile(&self, layers: &[Layer<'_>], report: &mut Run<'_>) {
		let admission = matches!(report.caller, Caller::Admission { .. });
		let mut handles = Handles {
			survey: true,
			..Handles::default()
		};
		let mut unavailable = BTreeSet::new();
		for layer in layers {
			let mut outputs = vec![];
			let mut ready = vec![];
			for entry in layer {
				if let Some(dep) = entry.needs.iter().find(|key| unavailable.contains(*key)) {
					report.block(&entry.key, format!("Requires {dep}"));
					unavailable.insert(entry.key.clone());
				} else {
					ready.push(entry)
				}
			}
			let mut reads = stream::iter(ready)
				.map(|e| {
					let h = &handles;
					async move { (e, e.resource.observe(self, h, admission).await) }
				})
				.buffered(4);
			while let Some((entry, result)) = reads.next().await {
				match result {
					Ok((obs, output)) => {
						report.observe(&entry.key, obs);
						outputs.push((&entry.resource, output))
					}
					Err(e) => {
						report.fail(false, &entry.key, &e, entry.resource.remedy());
						unavailable.insert(entry.key.clone());
					}
				}
			}
			drop(reads);
			for (resource, output) in outputs {
				handles.install(resource, output)
			}
		}
		if report.failed {
			return;
		}
		let actions = &report.offer.actions;
		let authorized = match report.caller {
			Caller::Host { apply: true, .. } | Caller::Reset(Some(_)) => true,
			Caller::Host { apply: false, .. } | Caller::Reset(None) | Caller::Observe => return,
			Caller::Admission { seat, .. } => actions
				.iter()
				.all(|(k, v)| v.changes.is_empty() || k == seat && v.changes == [Change::Seat]),
			Caller::Operator { before, node } => actions::approved(&before.actions, actions, node),
		};
		if !authorized {
			report.block(
				"deployment",
				"The plan changed or a prerequisite needs separate approval.".into(),
			);
			return;
		}
		if actions.values().all(|o| o.changes.is_empty()) {
			return;
		}
		drop(handles);
		let mut live = Handles::default();
		for entry in layers.iter().flatten() {
			let key = &entry.key;
			let resource = &entry.resource;
			let (obs, output) = match resource.observe(self, &live, admission).await {
				Ok(pair) => pair,
				Err(e) => {
					report.fail(false, key, &e, resource.remedy());
					return;
				}
			};
			let before = &report.offer.actions[key];
			if !before.covers(&obs) {
				report.block(key, "Resource changed. Review a new plan.".into());
				return;
			}
			if obs.changes.is_empty() {
				live.install(resource, output);
				report.observe(key, obs);
				continue;
			}
			if let Err(e) = report.before(key) {
				report.fail(false, key, &e, "Review the latest plan.");
				return;
			}
			if let Err(e) = resource.perform(self, &live, &obs, output).await {
				report.fail(true, key, &e, resource.remedy());
				return;
			}
			match resource.observe(self, &live, admission).await {
				Ok((after, output)) if after.changes.is_empty() => {
					live.install(resource, output);
					report.observe(key, after);
				}
				Ok((after, _))
					if matches!(resource, Resource::ManagedRoom(_))
						&& matches!(after.changes.as_slice(), [Change::Policy { .. }]) =>
				{
					report.block(
						key,
						"Management is restored. Review the remaining policy change before applying it.".into(),
					);
					return;
				}
				Ok(_) => {
					report.block(
						key,
						"The change could not be verified. Check the resource before trying again.".into(),
					);
					return;
				}
				Err(e) => {
					report.fail(true, key, &e, resource.remedy());
					return;
				}
			}
		}
	}
}
