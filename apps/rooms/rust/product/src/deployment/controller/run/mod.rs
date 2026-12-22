//! One request holds the deployment lease from target selection through
//! verification. Only a successful survey can produce an approved plan.
mod execute;
use super::{
	Baseline, Change, Controller, Observation, Result, Scope, Step, admission, host, inputs, live, operation, report,
	reset, schedule,
};

use glowcap::{PendingWork, Runtime, RuntimeConfig, iroh};
use live::Deployment;
use report::{Publication, Report};
use reset::Progress;
use serde_json::{Value, json};
use std::{
	collections::BTreeMap,
	path::Path,
	time::{Duration, Instant},
};

pub(super) type Plan = BTreeMap<Step, Observation>;
fn approved(review: &Plan, current: &Plan, scope: &Scope) -> bool {
	current.iter().all(|(key, now)| {
		let Some(before) = review.get(key) else { return false };
		before.covers(now) && (now.changes.is_empty() || scope.includes(key))
	})
}

pub(super) enum Caller<'a> {
	Reset(Option<&'a str>),
	Host {
		detail: bool,
		apply: bool,
		node: Option<&'a str>,
	},
	Observe,
	Operator {
		before: &'a Offer,
		node: &'a str,
	},
	Admission {
		grant: &'a admission::Grant,
		seat: &'a Step,
	},
}
#[derive(Default)]
pub(super) struct Offer {
	revision: String,
	generation: String,
	actions: Plan,
	pub grants: Vec<admission::Grant>,
}
struct Approved(Plan);
impl Approved {
	pub fn covers(&self, key: &Step, live: &Observation) -> bool {
		let Some(before) = self.0.get(key) else {
			return false;
		};
		// A new link cannot be known before its agent starts. Only the
		// verified start in this same plan may supply that link.
		if before.covers(live) {
			return true;
		}
		let Step::Control(bot, _) = key else { return false };
		before.changes == [Change::Control(None)]
			&& matches!(live.changes.as_slice(), [Change::Control(Some(_))])
			&& self
				.0
				.get(&Step::Agent(bot.clone()))
				.is_some_and(|agent| agent.changes == [Change::Start])
	}
}
pub(super) struct Run<'a> {
	caller: Caller<'a>,
	controller: &'a Controller,
	last_progress: Option<Instant>,
	offer: Offer,
	pub report: Report,
}
impl<'a> Run<'a> {
	pub(super) fn new(controller: &'a Controller, caller: Caller<'a>) -> Result<Self> {
		Ok(Self {
			caller,
			controller,
			last_progress: None,
			offer: Offer {
				revision: operation()?,
				..Offer::default()
			},
			report: Report::default(),
		})
	}
	pub(super) fn target(&mut self, cfg: &Baseline, dependencies: schedule::Dependencies) -> Result<()> {
		let generation = self.report.target(cfg, dependencies)?;

		if let Caller::Operator { before, .. } = self.caller
			&& before.generation != generation
		{
			return Err("deployment inputs changed since review".into());
		}
		if matches!(self.caller, Caller::Observe | Caller::Host { .. }) {
			self.offer.grants = admission::declarations(cfg, generation);
		}
		self.offer.generation = generation.to_owned();
		Ok(())
	}
	fn ready(&mut self, key: &Step) -> bool {
		if let Some(prerequisite) =
			key.blocked_by(&self.report.dependencies, |dep| self.offer.actions.contains_key(dep))
		{
			self.report.skip(key, &prerequisite);
			return false;
		}
		true
	}
	pub(super) fn observe(&mut self, key: &Step, obs: Observation) {
		self.report.observe(key, &obs);
		self.offer.actions.insert(key.clone(), obs);
	}
	fn admission(&self) -> bool {
		matches!(self.caller, Caller::Admission { .. })
	}
	fn approve(&mut self, scope: &Scope) -> Option<Approved> {
		if self.report.failed {
			return None;
		}
		let actions = &self.offer.actions;
		let authorized = match self.caller {
			Caller::Host { apply: true, .. } => actions
				.iter()
				.all(|(step, obs)| obs.changes.is_empty() || scope.host_allows(step)),
			Caller::Reset(Some(_)) => true,
			Caller::Host { apply: false, .. } | Caller::Reset(None) | Caller::Observe => return None,
			Caller::Admission { seat, .. } => actions
				.iter()
				.all(|(k, v)| v.changes.is_empty() || k == seat && v.changes == [Change::Seat]),
			Caller::Operator { before, .. } => approved(&before.actions, actions, scope),
		};
		if !authorized {
			self.report.block(
				&Step::Deployment,
				"The plan changed or a prerequisite needs separate approval.".into(),
			);
			return None;
		}
		if actions.values().all(|o| o.changes.is_empty()) {
			return None;
		}
		Some(Approved(std::mem::take(&mut self.offer.actions)))
	}
	/// Publish the first check immediately. Subsequent reads share a
	/// progress update, but every mutation has its own withdrawal boundary.
	pub(super) fn checking(&mut self) -> Result<()> {
		self.progress(None)
	}
	/// A withdrawn approval stops the run, not the resource. Keep the last
	/// observation visible even if publishing progress or reading the queue fails.
	pub(super) fn proceed(&mut self, key: &Step, observed: &Observation) -> bool {
		let change = (!observed.changes.is_empty()).then_some(key);
		if let Err(error) = self.progress(change) {
			self.report.observe(key, observed);
			self.report
				.fail(false, &Step::Deployment, &error, "Review the latest plan.");
			return false;
		}
		true
	}
	fn progress(&mut self, change: Option<&Step>) -> Result<()> {
		let Caller::Operator { before, node } = self.caller else {
			return Ok(());
		};
		if let Some(key) = change {
			self.report.working(key)?;
		} else if self
			.last_progress
			.is_some_and(|at| at.elapsed() < Duration::from_secs(3))
		{
			return Ok(());
		}
		let mut view = self.report.view(
			&self.offer.revision,
			Publication::Active {
				request: &before.revision,
				node,
			},
		);
		self.controller.publish(&mut view)?;
		self.last_progress = Some(Instant::now());
		self.controller.boundary(&self.offer.revision)
	}
	pub(super) fn finish(self, root: &Path) -> Result<(Value, Offer)> {
		let publication = match self.caller {
			Caller::Observe => Publication::Review,
			Caller::Operator { .. } | Caller::Host { detail: false, .. } => Publication::Closed,
			_ => Publication::Detail,
		};
		let mut report = self.report.view(&self.offer.revision, publication);
		if let Caller::Host { node, .. } = self.caller {
			if let Some(node) = node {
				report["node"] = json!(node);
				if self.report.converged() {
					report["summary"] = json!(format!("Verified {node} and its prerequisites."));
				}
			}
			report["admissionDirectories"] = admission::paths(root, &self.offer.grants)?
		}
		if matches!(self.caller, Caller::Reset(Some(_))) && self.report.converged() {
			report["reset"] = json!(true);
			report["rebuilding"] = json!(false);
			report["summary"] = json!("Rooms data was reset and the configuration verified.");
		} else if !matches!(self.caller, Caller::Operator { .. } | Caller::Admission { .. }) {
			Progress::read(root)?.describe(&mut report);
		}
		Ok((report, self.offer))
	}
	async fn execute(&mut self, root: &Path, maintenance: Option<&Path>) -> Result<Option<Value>> {
		let _locks = host::lock(root, maintenance)?;
		let progress = Progress::read(root)?;
		match (progress, &self.caller) {
			(Progress::Rebuilding, Caller::Reset(_)) => return Err(reset::REBUILD.into()),
			(Progress::Interrupted, Caller::Reset(_)) => {}
			(Progress::Interrupted, _) => return Err(reset::INTERRUPTED.into()),
			_ => {}
		}
		// All writers use the same Compose lease, including a registration
		// made through a room grant. A watch or plain preview takes no lease.
		let writer = match self.caller {
			Caller::Observe | Caller::Host { apply: false, .. } => None,
			_ => Some(host::Writer::acquire(root)?),
		};
		let mut cfg = Baseline::saved(root)?.ok_or("missing baseline.json")?;
		let scope = match self.caller {
			Caller::Admission { grant, seat } => grant.register(root, &mut cfg, seat)?,
			Caller::Operator { node, .. } | Caller::Host { node: Some(node), .. } => Scope::parse(node)?,
			Caller::Host { node: None, .. } | Caller::Observe | Caller::Reset(_) => Scope::All,
		};
		let schedule::Schedule { layers, dependencies } = cfg.schedule(&scope)?;
		self.target(&cfg, dependencies)?;
		let inputs = if let Caller::Reset(confirm) = self.caller {
			let lease = writer.as_ref().ok_or("reset requires the host lock")?;
			let inventory = reset::Inventory::read(lease, &cfg).await?;
			let Some(digest) = confirm else {
				return Ok(Some(inventory.preview(&cfg)?));
			};
			inventory.rebuild(digest).await?
		} else {
			inputs::Inputs::default()
		};
		let provider = iroh::provider(rooms_platform::serving::iroh_config(iroh::Reachability::Discovery));
		let host = glowcap::Host::with_options(rooms_glowcap::host_options())?;
		let rt = Runtime::open(RuntimeConfig::providers([provider]).adopt_host(&host)).await?;
		let deployment = Deployment {
			root,
			cfg: &cfg,
			inputs: &inputs,
			rt: &rt,
		};
		let result = self.survey(&deployment, &layers).await;
		if result.is_ok()
			&& let Some(lease) = &writer
			&& let Some(approved) = self.approve(&scope)
		{
			self.apply(&deployment, lease, &layers, approved).await;
		}
		rt.close(PendingWork::Cancel).await?;
		result?;
		let completes_reset = match self.caller {
			Caller::Reset(Some(_)) => true,
			Caller::Host {
				apply: true,
				node: None,
				..
			} => progress == Progress::Rebuilding,
			_ => false,
		};
		if completes_reset && self.report.converged() {
			reset::finish_rebuild(root)?;
		}
		Ok(None)
	}
}
pub(super) async fn once(
	maintenance: Option<&Path>,
	root: &Path,
	controller: &Controller,
	caller: Caller<'_>,
) -> Result<(Value, Offer)> {
	let mut run = Run::new(controller, caller)?;
	match run.execute(root, maintenance).await {
		Ok(Some(preview)) => return Ok((preview, Offer::default())),
		Ok(None) => {}
		Err(e) => run.report.fail(
			false,
			&Step::Deployment,
			&e,
			if matches!(run.caller, Caller::Operator { .. }) {
				"Review the latest plan."
			} else {
				"Check the configuration and deployment directory."
			},
		),
	}
	run.finish(root)
}

#[cfg(test)]
mod tests {
	use super::*;
	use std::os::unix::net::UnixDatagram;

	#[test]
	fn a_new_link_requires_the_matching_start_and_cannot_replace_a_reviewed_link() {
		let agent = Step::Agent("desk".into());
		let control = Step::Control("desk".into(), "@shared".into());
		let link = |digest| Observation::new(None, vec![Change::Control(digest)]);
		let mut approved = Approved(Plan::from([(control.clone(), link(None))]));
		assert!(!approved.covers(&control, &link(Some([1; 32]))));
		approved.0.insert(agent, Observation::new(None, vec![Change::Start]));
		assert!(approved.covers(&control, &link(Some([1; 32]))));
		approved.0.insert(control.clone(), link(Some([1; 32])));
		assert!(!approved.covers(&control, &link(Some([2; 32]))));
		assert!(!approved.covers(&Step::Control("desk".into(), "reader".into()), &link(Some([1; 32]))));
	}
	#[test]
	fn a_scoped_grant_cannot_start_an_agent() -> Result<()> {
		let controller = Controller::new(Default::default(), UnixDatagram::unbound()?);
		for node in [
			"access",
			"control/desk/@shared",
			"memberships",
			"seat/desk/work",
			"session/desk",
		] {
			let mut run = Run::new(
				&controller,
				Caller::Host {
					apply: true,
					node: Some(node),
					detail: false,
				},
			)?;
			run.observe(&Step::Agent("desk".into()), Observation::new(None, vec![Change::Start]));
			run.observe(
				&Step::Control("desk".into(), "@shared".into()),
				Observation::new(None, vec![Change::Control(None)]),
			);
			assert!(run.approve(&Scope::parse(node)?).is_none());
		}
		Ok(())
	}
	#[test]
	fn a_review_cannot_grow_during_execution() -> Result<()> {
		let controller = Controller::new(Default::default(), UnixDatagram::unbound()?);
		let mut survey = Run::new(&controller, Caller::Observe)?;
		let start = || Observation::new(None, vec![Change::Start]);
		survey.observe(&Step::Agent("desk".into()), start());
		assert!(survey.approve(&Scope::All).is_none());
		let caller = || Caller::Operator {
			before: &survey.offer,
			node: "bot/desk",
		};
		let mut repair = Run::new(&controller, caller())?;
		repair.observe(&Step::Agent("desk".into()), start());
		repair.observe(
			&Step::Owner,
			Observation::new(None, vec![Change::Register("pat".into())]),
		);
		assert!(repair.approve(&Scope::parse("bot/desk")?).is_none());

		let mut repair = Run::new(&controller, caller())?;
		repair.observe(&Step::Agent("desk".into()), start());
		let approved = repair.approve(&Scope::parse("bot/desk")?).unwrap();
		repair
			.report
			.observe(&Step::Agent("desk".into()), &Observation::new(None, vec![]));
		assert!(repair.report.converged());
		assert!(approved.covers(&Step::Agent("desk".into()), &start()));
		assert!(!approved.covers(&Step::Owner, &start()));
		assert!(!approved.covers(
			&Step::Agent("desk".into()),
			&Observation::new(None, vec![Change::Control(None)])
		));
		Ok(())
	}

	#[test]
	fn starting_an_agent_cannot_replace_a_reviewed_operator_link() {
		let key = Step::Control("desk".into(), "@shared".into());
		let link = |digest| Observation::new(None, vec![Change::Control(digest)]);
		let plan = |digest| {
			Approved(Plan::from([
				(Step::Agent("desk".into()), Observation::new(None, vec![Change::Start])),
				(key.clone(), link(digest)),
			]))
		};
		let restart = plan(Some([1; 32]));
		assert!(restart.covers(&key, &link(Some([1; 32]))));
		assert!(!restart.covers(&key, &link(Some([2; 32]))));
		assert!(!restart.covers(&key, &link(None)));
		assert!(plan(None).covers(&key, &link(Some([2; 32]))));
	}

	#[test]
	fn a_room_grant_can_only_approve_its_own_seat() -> Result<()> {
		let controller = Controller::new(Default::default(), UnixDatagram::unbound()?);
		let cfg: Baseline = serde_json::from_value(
			json!({"owner":"pat","rooms":[{"name":"work","policy":"private","admit":["desk"]}],"bots":{"desk":{"state":"running","harness":"pi","permission":"full"}}}),
		)?;
		let grant = admission::declarations(&cfg, &cfg.generation()?).pop().unwrap();
		let seat = grant.seat("desk")?;
		for (key, change, allowed) in [
			(Step::Seat("desk".into(), "work".into()), Change::Seat, true),
			(Step::Seat("desk".into(), "other".into()), Change::Seat, false),
			(Step::Agent("desk".into()), Change::Start, false),
		] {
			let mut run = Run::new(
				&controller,
				Caller::Admission {
					grant: &grant,
					seat: &seat,
				},
			)?;
			run.observe(&key, Observation::new(None, vec![change]));
			assert_eq!(run.approve(&Scope::One(seat.clone())).is_some(), allowed);
		}
		Ok(())
	}
	#[test]
	fn approval_binds_resource_identity_and_parameters_even_with_identical_copy() {
		let observe = |id: &str, digest| {
			Plan::from([(
				Step::Agent("a".into()),
				Observation::new(Some(id.into()), vec![Change::Control(Some([digest; 32]))]),
			)])
		};
		let original = observe("first", 1);
		assert!(approved(&original, &original, &Scope::Bots));
		assert!(!approved(&original, &original, &Scope::Rooms));
		assert!(!approved(&original, &observe("second", 1), &Scope::Bots));
		assert!(!approved(&original, &observe("first", 2), &Scope::Bots));
		let mut expanded = original.clone();
		expanded.insert(
			Step::Owner,
			Observation::new(None, vec![Change::Register("pat".into())]),
		);
		assert!(!approved(&expanded, &expanded, &Scope::parse("bot/a").unwrap()));
	}
}
