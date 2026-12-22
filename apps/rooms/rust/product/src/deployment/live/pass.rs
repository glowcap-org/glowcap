//! Observe independent resources together. Only the writer performs an
//! approved change, then reads it back before exposing it to dependants.
use super::*;
use futures_util::{StreamExt, stream};
use resources::{Bot, Layer, Resource};
use std::collections::BTreeMap;

#[derive(Default)]
struct Handles {
	shared: Option<Shared>,
	rooms: BTreeMap<String, rooms::Target>,
	sessions: BTreeMap<String, rooms::Member>,
	processes: Processes,
	restarting: BTreeSet<String>,
}
// Carry the identity with its live handle. A read result cannot be installed
// on a different resource or applied with another session's preparation.
enum Observed<'a> {
	Owner(Shared),
	Room(&'a Room, Option<rooms::Target>),
	Session(&'a str, rooms::Member),
	Prepare(Bot<'a>, Box<members::Session>),
	Seat(&'a str, &'a Room),
	Agent(Bot<'a>),
	Stop(&'a str),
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
	fn install(&mut self, observed: Observed<'_>) {
		match observed {
			Observed::Owner(w) => self.shared = Some(w),
			Observed::Room(r, Some(target)) => {
				self.rooms.insert(r.name.clone(), target);
			}
			Observed::Session(name, w) => {
				self.sessions.insert(name.into(), w);
			}
			Observed::Prepare(..)
			| Observed::Room(_, None)
			| Observed::Seat(..)
			| Observed::Agent(_)
			| Observed::Stop(_) => {}
		}
	}
}
impl<'a> Resource<'a> {
	fn remedy(&self) -> &'static str {
		match self {
			Self::Shared => "Check the shared session and its directory.",
			Self::ManagedRoom(_) => "Check the room identity and manager seat.",
			Self::Seat(..) => "Check the bot session and room manager.",
			Self::Session(_) | Self::Agent(_) => "Check the member session and active turns.",
			Self::Stop(_) => "Inspect active work before stopping this bot.",
		}
	}
	async fn observe(&self, d: &Deployment<'_>, h: &Handles, admission: bool) -> Result<(Observation, Observed<'a>)> {
		let pending = |change| Observation::new(None, vec![change]);
		match self {
			Self::Shared => {
				let (w, obs) = bounded(d.owner(&h.processes)).await?;
				Ok((obs, Observed::Owner(w)))
			}
			Self::ManagedRoom(r) => {
				let Some(w) = h.joined() else {
					return Ok((
						pending(Change::Manage {
							policy: r.policy.clone(),
							source: actions::Management::Create,
						}),
						Observed::Room(r, None),
					));
				};
				let (target, obs) = bounded(rooms::observe(d.root, d.rt, w, r)).await?;
				Ok((obs, Observed::Room(r, target)))
			}
			Self::Session(bot) => {
				let Bot { name, spec } = *bot;
				let authority = &h.shared()?.authority;
				if admission {
					let id = h
						.processes
						.find(&d.root.join("bots").join(name), "member-session")
						.await?
						.ok_or("start the bot session first")?;
					let target = spec.nickname(name);
					let (bot, previous) = members::inspect(d.rt, &id, authority, target, h.processes.cached()).await?;
					if previous.is_some() {
						return Err(registration_failure(target));
					}
					return Ok((Observation::new(Some(id), vec![]), Observed::Session(name, bot)));
				}
				let mut prepared = members::observe(d, *bot, authority, &h.processes).await?;
				let changes = prepared.change().into_iter().collect::<Vec<_>>();
				let id = prepared.identity.clone();
				let output = if changes.is_empty() {
					Observed::Session(name, prepared.client.take().ok_or("missing session")?)
				} else {
					Observed::Prepare(*bot, Box::new(prepared))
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
					Observed::Seat(name, r),
				))
			}
			Self::Agent(bot) => {
				let Bot { name, spec } = *bot;
				let mut changes = vec![];
				let agent = if h.restarting.contains(name) {
					None
				} else {
					h.processes.find(&d.root.join("bots").join(name), "bot").await?
				};
				if let Some(id) = &agent {
					members::verify_agent(id, spec).await?;
				} else {
					changes.push(Change::Start)
				}
				if d.cfg.operate_bots {
					match (h.joined(), &agent) {
						(Some(w), Some(id)) => changes.extend(bounded(capabilities::bot(d.rt, w, id, None)).await?),
						_ => changes.push(Change::Control(None)),
					}
				}
				Ok((Observation::new(agent, changes), Observed::Agent(*bot)))
			}
			Self::Stop(name) => {
				let identity = members::running_processes(d.root, name, &h.processes).await?;
				let changes = if identity.is_some() { vec![Change::Stop] } else { vec![] };
				Ok((Observation::new(identity, changes), Observed::Stop(name)))
			}
		}
	}
}
impl Observed<'_> {
	async fn perform(
		self,
		writer: &host::Writer<'_>,
		d: &Deployment<'_>,
		h: &Handles,
		obs: &Observation,
	) -> Result<()> {
		match self {
			Self::Owner(w) => bounded(d.update_owner(&w, obs)).await?,
			Self::Room(r, _) => bounded(rooms::perform(d.root, h.owner()?, r, obs)).await?,
			Self::Prepare(bot, prepared) => members::prepare(writer, bot, &h.shared()?.authority, *prepared).await?,
			Self::Seat(name, r) => {
				let w = h.sessions.get(name).ok_or("session missing")?;
				let target = h.rooms.get(&r.name).ok_or("room missing")?;
				bounded(rooms::join(d.rt, &w.space, &r.name, target)).await?;
			}
			Self::Agent(Bot { name, spec }) => {
				if obs.changes.contains(&Change::Start) {
					writer.bots("up", &[name]).await?;
				}
				if let Some(change) = obs.changes.iter().find(|c| matches!(c, Change::Control(_))) {
					let id = h
						.processes
						.find(&d.root.join("bots").join(name), "bot")
						.await?
						.ok_or("agent unavailable")?;
					if obs.identity.is_none() {
						members::verify_agent(&id, spec).await?;
					}
					if obs.identity.as_ref().is_some_and(|prior| prior != &id) {
						return Err("agent was replaced".into());
					}
					bounded(capabilities::bot(d.rt, h.owner()?, &id, Some(change))).await?;
				}
			}
			Self::Stop(name) => writer.bots("down", &[name]).await?,
			Self::Session(..) => return Err("session already prepared".into()),
		}
		Ok(())
	}
}
impl Deployment<'_> {
	pub async fn survey(&self, layers: &[Layer<'_>], run: &mut Run<'_>) -> Result<()> {
		let admission = run.admission();
		let mut handles = Handles {
			processes: Processes::snapshot(self.root).await?,
			..Handles::default()
		};
		let mut unavailable = BTreeSet::new();
		for layer in layers {
			let mut outputs = vec![];
			let mut restarting = vec![];
			let mut ready = vec![];
			for entry in layer {
				if let Some(dep) = entry.needs.iter().find(|key| unavailable.contains(*key)) {
					run.report.skip(&entry.key, dep);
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
						run.observe(&entry.key, obs);
						match output {
							// Only the restart decision survives the survey. The writer
							// reads and verifies the actual profile at the point of use.
							Observed::Prepare(Bot { name, .. }, p) => {
								if p.restart() {
									restarting.push(name);
								} else if let Some(client) = p.client {
									outputs.push(Observed::Session(name, client));
								}
							}
							Observed::Owner(_) | Observed::Room(_, Some(_)) | Observed::Session(..) => {
								outputs.push(output)
							}
							_ => {}
						}
					}
					Err(e) => {
						run.report.fail(false, &entry.key, &e, entry.resource.remedy());
						unavailable.insert(entry.key.clone());
					}
				}
			}
			drop(reads);
			handles.restarting.extend(restarting.into_iter().map(str::to_owned));
			for output in outputs {
				handles.install(output)
			}
		}
		Ok(())
	}
	pub async fn apply(&self, writer: &host::Writer<'_>, layers: &[Layer<'_>], run: &mut Run<'_>, approved: Approved) {
		let admission = run.admission();
		let mut live = Handles::default();
		for entry in layers.iter().flatten() {
			let key = &entry.key;
			let resource = &entry.resource;
			let (obs, output) = match resource.observe(self, &live, admission).await {
				Ok(pair) => pair,
				Err(e) => {
					run.report.fail(false, key, &e, resource.remedy());
					return;
				}
			};
			if !approved.covers(key, &obs) {
				run.report.block(key, "Resource changed. Review a new plan.".into());
				return;
			}
			if obs.changes.is_empty() {
				live.install(output);
				run.report.observe(key, &obs);
				continue;
			}
			if let Err(e) = run.before(key) {
				run.report.fail(false, key, &e, "Review the latest plan.");
				return;
			}
			if let Err(e) = output.perform(writer, self, &live, &obs).await {
				run.report.fail(true, key, &e, resource.remedy());
				return;
			}
			match resource.observe(self, &live, admission).await {
				Ok((after, output)) if after.changes.is_empty() => {
					live.install(output);
					run.report.observe(key, &after);
				}
				Ok((after, _))
					if matches!(resource, Resource::ManagedRoom(_))
						&& matches!(after.changes.as_slice(), [Change::Policy { .. }]) =>
				{
					run.report.block(
						key,
						"Management is restored. Review the remaining policy change before applying it.".into(),
					);
					return;
				}
				Ok(_) => {
					run.report.block(
						key,
						"The change could not be verified. Check the resource before trying again.".into(),
					);
					return;
				}
				Err(e) => {
					run.report.fail(true, key, &e, resource.remedy());
					return;
				}
			}
		}
	}
}
