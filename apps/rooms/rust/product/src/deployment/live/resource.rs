//! A read binds a proposed change to the live handle that would perform it.
use super::*;
use schedule::{Bot, Step};
use std::collections::BTreeMap;

#[derive(Default)]
pub struct Handles {
	shared: Option<Shared>,
	rooms: BTreeMap<String, rooms::Target>,
	sessions: BTreeMap<String, rooms::Member>,

	inventory: capabilities::Inventory,
	agents: BTreeMap<String, Agent>,
	// Survey only. These agents can identify existing links but cannot issue them.
	restarting: BTreeMap<String, Agent>,
}
// Carry the identity with its live handle. A read result cannot be installed
// on a different resource or applied with another session's preparation.
struct Agent {
	id: AgentId,
	link: tokio::sync::OnceCell<String>,
}
impl Agent {
	fn new(id: AgentId) -> Self {
		Self {
			id,
			link: Default::default(),
		}
	}
	async fn link(&self, provider: &impl Connections) -> Result<&str> {
		Ok(self
			.link
			.get_or_try_init(|| async {
				provider
					.operator_link(&self.id)
					.await
					.map_err(|_| Fault::Said("No operator link. Check the agent and its session".into()))
			})
			.await?
			.as_str())
	}
}
enum Observed<'a, C> {
	Owner(Shared),
	Room(&'a Room, Option<rooms::Target>),
	Session(&'a str, rooms::Member),
	Prepare(Bot<'a>, Box<members::Session<C>>),
	Seat(&'a str, &'a str),
	Agent(&'a str, Option<AgentId>),
	Operation(&'a str, &'a str),
	Control(&'a str, &'a str),
	Stop(&'a str, Running),
}
impl Handles {
	fn shared(&self) -> Result<&Shared> {
		self.shared.as_ref().ok_or("shared session unavailable".into())
	}
	fn member(&self, key: &str) -> Option<&rooms::Member> {
		if key == SHARED {
			self.shared.as_ref().filter(|s| s.joined).map(|s| &s.member)
		} else {
			self.sessions.get(key)
		}
	}
	fn recipient(&self, key: &str) -> Result<&Space> {
		self.member(key)
			.map(|m| &m.space)
			.ok_or("recipient session unavailable".into())
	}
	pub fn install(&mut self, read: Read<'_, impl Preparation>) -> Observation {
		self.keep(read.output);
		read.observation
	}
	fn keep(&mut self, observed: Observed<'_, impl Preparation>) {
		match observed {
			Observed::Owner(w) => self.shared = Some(w),
			Observed::Room(r, Some(target)) => {
				self.rooms.insert(r.name.clone(), target);
			}
			Observed::Session(name, w) => {
				self.sessions.insert(name.into(), w);
			}
			Observed::Agent(name, Some(id)) => {
				self.agents.insert(name.into(), Agent::new(id));
			}
			Observed::Prepare(..)
			| Observed::Room(_, None)
			| Observed::Seat(..)
			| Observed::Agent(_, None)
			| Observed::Control(..)
			| Observed::Operation(..)
			| Observed::Stop(..) => {}
		}
	}
}
impl Step {
	pub fn remedy(&self) -> &'static str {
		match self {
			Self::Deployment => "Review the deployment.",
			Self::Owner => "Check the shared session and its directory.",
			Self::Room(_) => "Check the room identity and manager seat.",
			Self::Seat(..) => "Check the bot session and room manager.",
			Self::Session(_) | Self::Agent(_) => "Check the member session and active turns.",
			Self::Operation(..) => "Check the directory capability and recipient session.",
			Self::Control(..) => "Check the bot operator link and recipient session.",
			Self::Stop(_) => "Inspect active work before stopping this bot.",
			Self::Remove(_) => "Review removal on the host.",
		}
	}
	pub async fn read<'a, P: Provider>(
		&'a self,
		deployment: &'a Deployment<'_, P>,
		handles: &Handles,
		admission: bool,
	) -> Result<Read<'a, P::Changes>> {
		let (observation, output) = self.observe(deployment, handles, admission).await?;
		Ok(Read { observation, output })
	}
	async fn observe<'a, P: Provider>(
		&'a self,
		d: &'a Deployment<'_, P>,
		h: &Handles,
		admission: bool,
	) -> Result<(Observation, Observed<'a, P::Changes>)> {
		let pending = |change| Observation::new(None, Some(change));
		match self {
			Self::Deployment | Self::Remove(_) => Err("not an executable step".into()),
			Self::Owner => {
				let (w, obs) = bounded(d.owner()).await?;
				Ok((obs, Observed::Owner(w)))
			}
			Self::Room(name) => {
				let r = d
					.cfg
					.rooms
					.iter()
					.find(|row| row.name == name.as_ref())
					.ok_or("missing room")?;
				let Some(manager) = h.member(&r.manager) else {
					return Ok((
						pending(Change::Manage {
							policy: r.policy,
							source: Management::Create,
						}),
						Observed::Room(r, None),
					));
				};
				let (target, obs) = bounded(rooms::observe(d.root, d.rt, &manager.space, r)).await?;
				Ok((obs, Observed::Room(r, target)))
			}
			Self::Session(bot) => {
				let bot = d.cfg.bot(bot)?;
				let Bot { name, spec } = bot;
				let authority = &h.shared()?.authority;
				if admission {
					let id = d
						.provider
						.session(d.root, name)
						.await?
						.ok_or("start the bot session first")?;
					let target = spec.nickname(name);
					let (bot, previous) =
						members::inspect(d.rt, d.provider, &id, authority, target, d.provider.cached()).await?;
					if previous.is_some() {
						return Err(registration_failure(target));
					}
					return Ok((Observation::new(Some(id.review()), None), Observed::Session(name, bot)));
				}
				let mut prepared = members::observe(d, bot, authority).await?;
				let change = prepared.change();
				let id = prepared.identity();
				let output = if change.is_none() {
					Observed::Session(name, prepared.client.take().ok_or("missing session")?)
				} else {
					Observed::Prepare(bot, Box::new(prepared))
				};
				Ok((Observation::new(id, change), output))
			}
			Self::Seat(name, r) => {
				let missing = match (h.member(name), h.rooms.get(r.as_ref())) {
					(Some(w), Some(target)) => bounded(w.missing(r, target)).await?,
					_ => true,
				};
				Ok((
					Observation::new(None, missing.then_some(Change::Seat)),
					Observed::Seat(name, r),
				))
			}
			Self::Agent(bot) => {
				let bot = d.cfg.bot(bot)?;
				let Bot { name, spec } = bot;

				let agent = if h.restarting.contains_key(name) {
					None
				} else {
					d.provider.agent(d.root, name).await?
				};
				if let Some(id) = &agent {
					members::verify_agent(d.provider, id, spec).await?;
				}
				Ok((
					Observation::new(
						agent.as_ref().map(|id| id.0.clone()),
						agent.is_none().then_some(Change::Start),
					),
					Observed::Agent(name, agent),
				))
			}
			Self::Operation(session, id) => {
				let change = bounded(h.inventory.operation(
					d.rt,
					d.provider,
					h.shared()?,
					h.member(session).map(|m| &m.space),
					id,
					None,
				))
				.await?;
				Ok((Observation::new(None, change), Observed::Operation(session, id)))
			}
			Self::Control(bot, session) => {
				let change = match h.agents.get(bot.as_ref()).or_else(|| h.restarting.get(bot.as_ref())) {
					Some(agent) => {
						bounded(capabilities::bot(
							d.rt,
							h.member(session).map(|m| &m.space),
							agent.link(d.provider).await?,
							None,
						))
						.await?
					}
					None => Some(Change::Control(None)),
				};
				Ok((Observation::new(None, change), Observed::Control(bot, session)))
			}
			Self::Stop(name) => {
				let running = members::running(d.root, name, d.provider).await?;
				let obs = if running.empty() {
					Observation::new(None, None)
				} else {
					Observation::new(Some(serde_json::to_string(&running)?), Some(Change::Stop))
				};
				Ok((obs, Observed::Stop(name, running)))
			}
		}
	}
}
pub struct Read<'a, C> {
	pub observation: Observation,
	output: Observed<'a, C>,
}
impl<C: Preparation> Read<'_, C> {
	pub async fn perform<P: Provider<Changes = C>>(
		self,
		writer: &host::Writer<'_>,
		d: &Deployment<'_, P>,
		h: &Handles,
	) -> Result<Observation> {
		let obs = &self.observation;
		match self.output {
			Observed::Owner(w) => bounded(d.update_owner(writer, &w, obs)).await?,
			Observed::Room(r, _) => bounded(rooms::perform(d.root, h.recipient(&r.manager)?, r, obs)).await?,
			Observed::Prepare(bot, prepared) => {
				members::prepare(d.provider, writer, bot, &h.shared()?.authority, *prepared).await?
			}
			Observed::Seat(name, r) => {
				let w = h.member(name).ok_or("session missing")?;
				let target = h.rooms.get(r).ok_or("room missing")?;
				bounded(rooms::join(d.rt, &w.space, r, target)).await?;
			}
			Observed::Agent(name, None) => d.provider.start_agent(writer, name).await?,
			Observed::Agent(_, Some(_)) => return Err("agent already started".into()),
			Observed::Operation(session, id) => {
				bounded(h.inventory.operation(
					d.rt,
					d.provider,
					h.shared()?,
					Some(h.recipient(session)?),
					id,
					obs.change(),
				))
				.await?;
			}
			Observed::Control(bot, session) => {
				let agent = h.agents.get(bot).ok_or("agent unavailable")?;
				bounded(capabilities::bot(
					d.rt,
					Some(h.recipient(session)?),
					agent.link(d.provider).await?,
					obs.change(),
				))
				.await?;
			}
			Observed::Stop(name, running) => d.provider.stop(writer, name, &running).await?,
			Observed::Session(..) => return Err("session already prepared".into()),
		}
		Ok(self.observation)
	}
}

/// Only live handles needed by later steps survive a survey layer. Drop
/// staged profile bytes as soon as each bot has been inspected.
pub struct Batch<'a, C> {
	outputs: Vec<Observed<'a, C>>,
	restarting: Vec<(&'a str, AgentId)>,
}
impl<'a, C: Preparation> Batch<'a, C> {
	pub fn new() -> Self {
		Self {
			outputs: Vec::new(),
			restarting: Vec::new(),
		}
	}
	pub fn retain(&mut self, read: Read<'a, C>) -> Observation {
		match read.output {
			Observed::Prepare(Bot { name, .. }, p) => {
				// Restarting the process preserves its workspace and operator link.
				if p.restart()
					&& let Some(id) = p.agent
				{
					self.restarting.push((name, id));
				}
				if let Some(client) = p.client {
					self.outputs.push(Observed::Session(name, client));
				}
			}
			Observed::Owner(_) | Observed::Room(_, Some(_)) | Observed::Session(..) | Observed::Agent(..) => {
				self.outputs.push(read.output)
			}
			_ => {}
		}
		read.observation
	}
	pub fn install(self, handles: &mut Handles) {
		for (name, id) in self.restarting {
			handles.restarting.insert(name.into(), Agent::new(id));
		}
		for output in self.outputs {
			handles.keep(output)
		}
	}
}
