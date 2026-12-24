//! One request holds the deployment lease from target selection through
//! verification. Only a successful survey can produce an approved plan.
mod execute;
mod execution;
#[cfg(test)]
mod memory;
use super::{
	Baseline, Change, Controller, Observation, Provider, Reset, Result, Scope, Step, admission, host, live, operation,
	report, reset, schedule,
};

use glowcap::PendingWork;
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
		before.covers(now) && (now.change().is_none() || scope.includes(key))
	})
}

pub(super) enum Caller<'a> {
	Reset(Option<&'a str>),
	Host {
		confirm: Option<&'a str>,
		expected: Option<&'a str>,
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
impl Caller<'_> {
	fn expected_generation(&self) -> Option<&str> {
		match self {
			Self::Host { expected, .. } => *expected,
			Self::Operator { before, .. } => Some(&before.generation),
			Self::Reset(_) | Self::Observe | Self::Admission { .. } => None,
		}
	}
}

#[derive(Default)]
pub(super) struct Offer {
	revision: String,
	generation: String,
	actions: Plan,
	pub grants: Vec<admission::Grant>,
}
struct Approved {
	actions: Plan,
	destroy: Vec<super::retirement::Destroy>,
}
impl Approved {
	pub fn covers(&self, key: &Step, live: &Observation) -> bool {
		let Some(before) = self.actions.get(key) else {
			return false;
		};
		// A new link cannot be known before its agent starts. Only the
		// verified start in this same plan may supply that link.
		if before.covers(live) {
			return true;
		}
		let Step::Control(bot, _) = key else { return false };
		before.change() == Some(&Change::Control(None))
			&& matches!(live.change(), Some(Change::Control(Some(_))))
			&& self
				.actions
				.get(&Step::Agent(bot.clone()))
				.is_some_and(|agent| agent.change() == Some(&Change::Start))
	}
}
pub(super) struct Run<'a> {
	caller: Caller<'a>,
	controller: &'a Controller,
	last_progress: Option<Instant>,
	offer: Offer,
	pub report: Report,
	execution: Option<execution::Execution>,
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
			execution: None,
		})
	}
	pub(super) fn target(&mut self, cfg: &Baseline, dependencies: schedule::Dependencies) -> Result<()> {
		let generation = self.report.target(cfg, dependencies)?;

		if self
			.caller
			.expected_generation()
			.is_some_and(|value| value != generation)
		{
			return Err("Saved target changed.".into());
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
		if self.report.blocks_execution() || matches!(self.caller, Caller::Host { .. }) && self.report.failed() {
			return None;
		}
		let actions = &self.offer.actions;
		let authorized = match self.caller {
			Caller::Host { apply, .. } => {
				if let Some((step, _)) = actions
					.iter()
					.find(|(step, obs)| obs.change().is_some() && !scope.host_allows(step))
				{
					self.execution = None;
					self.report.block(
						&Step::Deployment,
						format!("Review and apply {step} separately before continuing."),
					);
					return None;
				}
				if !apply {
					return None;
				}
				true
			}
			Caller::Reset(Some(_)) => true,
			Caller::Reset(None) | Caller::Observe => return None,
			Caller::Admission { seat, .. } => actions
				.iter()
				.all(|(k, v)| v.change().is_none() || k == seat && v.change() == Some(&Change::Seat)),
			Caller::Operator { before, .. } => approved(&before.actions, actions, scope),
		};
		if !authorized {
			self.report.block(
				&Step::Deployment,
				"The plan changed or a prerequisite needs separate approval.".into(),
			);
			return None;
		}
		let destroy = match self.caller {
			Caller::Host { .. } => {
				let execution::Execution::Approved(items) = self.execution.take()? else {
					return None;
				};
				items
			}
			_ => Vec::new(),
		};
		if destroy.is_empty() && actions.values().all(|o| o.change().is_none()) {
			return None;
		}
		Some(Approved {
			actions: std::mem::take(&mut self.offer.actions),
			destroy,
		})
	}
	/// Publish the first check immediately. Subsequent reads share a
	/// progress update, but every mutation has its own withdrawal boundary.
	pub(super) fn checking(&mut self) -> Result<()> {
		self.progress(None)
	}
	/// A withdrawn approval stops the run, not the resource. Keep the last
	/// observation visible even if publishing progress or reading the queue fails.
	pub(super) fn proceed(&mut self, key: &Step, observed: &Observation) -> bool {
		let change = observed.change().map(|_| key);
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
	fn publication(&self) -> Publication<'static> {
		match self.caller {
			Caller::Observe => Publication::Review,
			Caller::Operator { .. } => Publication::Closed,
			Caller::Host { detail, .. } => Publication::Host { detail },
			Caller::Admission { .. } | Caller::Reset(_) => Publication::Host { detail: true },
		}
	}
	pub(super) fn finish(self, root: &Path) -> Result<(Value, Offer)> {
		let mut report = self.report.view(&self.offer.revision, self.publication());
		if let Caller::Host { node, .. } = self.caller {
			if let Some(execution::Execution::Preview { digest, view }) = self.execution {
				if !self.report.failed() && !self.report.converged() {
					report["confirm"] = json!(digest);
				}
				report["execution"] = view;
			}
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
	fn refresh_management(&mut self, lease: &host::Writer<'_>) -> Result<()> {
		// A preparation can create a project before a later step fails.
		self.report.managed = host::Managed::read(lease.root)?;
		if matches!(
			self.caller,
			Caller::Host {
				apply: true,
				node: None,
				..
			}
		) && !self.report.failed()
		{
			let verified: Vec<_> = self.report.absent_managed().cloned().collect();
			self.report.managed.forget(lease, &verified)?;
		}
		Ok(())
	}
	async fn execute<P: Provider>(
		&mut self,
		provider: &P,
		root: &Path,
		maintenance: Option<&Path>,
	) -> Result<Option<Value>> {
		let _locks = host::lock(root, maintenance)?;
		let progress = Progress::read(root)?;
		let resetting = matches!(self.caller, Caller::Reset(_));
		if matches!(
			(progress, resetting),
			(Progress::Rebuilding, true) | (Progress::Interrupted, false)
		) {
			// No resource was inspected. The recovery instruction is the
			// entire refusal, including for a watcher publishing a closed plan.
			let mut report = self.report.view(&self.offer.revision, self.publication());
			progress.describe(&mut report);
			report["ok"] = json!(false);
			report["failure"] = report["summary"].clone();
			return Ok(Some(report));
		}
		// All writers use the same deployment lease, including a registration
		// made through a room grant. A removal preview also leases the local inventory.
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
		let schedule::Schedule { steps, dependencies } = cfg.schedule(&scope)?;
		self.report.managed = host::Managed::read(root)?;
		let removals = self.report.managed.retirements(&cfg, &scope);
		if !resetting {
			for step in &steps {
				let (Step::Session(name) | Step::Stop(name)) = step else {
					continue;
				};
				if !self.report.managed.owns(name) {
					continue;
				}
				if let Some(id) = provider.project(root, name)? {
					self.report.managed.verify(name, &id)?;
				}
			}
		}
		self.target(&cfg, dependencies)?;
		let inputs = if let Caller::Reset(confirm) = self.caller {
			let lease = writer.as_ref().ok_or("reset requires the host lock")?;
			match provider.reset(lease, &cfg, &removals, confirm).await? {
				Reset::Preview(reply) => return Ok(Some(reply)),
				Reset::Rebuilt(inputs) => {
					self.report.managed = host::Managed::default();
					inputs
				}
			}
		} else {
			P::Inputs::default()
		};
		let (_host, rt) = live::runtime(provider).await?;
		let deployment = Deployment {
			provider,
			root,
			cfg: &cfg,
			inputs: &inputs,
			rt: &rt,
		};
		let result = self.survey(&deployment, writer.as_ref(), &steps, removals).await;
		if result.is_ok()
			&& let Some(approved) = self.approve(&scope)
			&& let Some(lease) = &writer
		{
			self.apply(&deployment, lease, &steps, approved).await;
		}
		rt.close(PendingWork::Cancel).await?;
		result?;
		if let Some(lease) = &writer {
			self.refresh_management(lease)?;
		}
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
	match run.execute(&controller.provider, root, maintenance).await {
		Ok(Some(reply)) => return Ok((reply, Offer::default())),
		Ok(None) => {}
		Err(e) => run.report.fail(
			false,
			&Step::Deployment,
			&e,
			if run.caller.expected_generation().is_some() {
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
		let link = |digest| Observation::new(None, Some(Change::Control(digest)));
		let mut approved = Approved {
			actions: Plan::from([(control.clone(), link(None))]),
			destroy: vec![],
		};
		assert!(!approved.covers(&control, &link(Some([1; 32]))));
		approved
			.actions
			.insert(agent, Observation::new(None, Some(Change::Start)));
		assert!(approved.covers(&control, &link(Some([1; 32]))));
		approved.actions.insert(control.clone(), link(Some([1; 32])));
		assert!(approved.covers(&control, &link(Some([1; 32]))));
		assert!(!approved.covers(&control, &link(None)));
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
			for apply in [false, true] {
				let mut run = Run::new(
					&controller,
					Caller::Host {
						confirm: None,
						apply,
						node: Some(node),
						detail: true,
						expected: None,
					},
				)?;
				run.observe(&Step::Agent("desk".into()), Observation::new(None, Some(Change::Start)));
				run.observe(
					&Step::Control("desk".into(), "@shared".into()),
					Observation::new(None, Some(Change::Control(None))),
				);
				run.execution = Some(if apply {
					execution::Execution::Approved(vec![])
				} else {
					execution::Execution::Preview {
						digest: "test".into(),
						view: json!({}),
					}
				});
				assert!(run.approve(&Scope::parse(node)?).is_none());
				let (reply, _) = run.finish(Path::new("."))?;
				assert_eq!(reply["ok"], false);
				assert!(reply["failure"].as_str().unwrap().contains("bot/desk"));
				assert!(reply.get("confirm").is_none() && reply.get("execution").is_none());
			}
		}
		Ok(())
	}
	#[test]
	fn a_review_cannot_grow_during_execution() -> Result<()> {
		let controller = Controller::new(Default::default(), UnixDatagram::unbound()?);
		let mut survey = Run::new(&controller, Caller::Observe)?;
		let start = || Observation::new(None, Some(Change::Start));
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
			Observation::new(None, Some(Change::Register("pat".into()))),
		);
		assert!(repair.approve(&Scope::parse("bot/desk")?).is_none());

		let mut repair = Run::new(&controller, caller())?;
		repair.observe(&Step::Agent("desk".into()), start());
		let approved = repair.approve(&Scope::parse("bot/desk")?).unwrap();
		repair
			.report
			.observe(&Step::Agent("desk".into()), &Observation::new(None, None));
		assert!(repair.report.converged());
		assert!(approved.covers(&Step::Agent("desk".into()), &start()));
		assert!(!approved.covers(&Step::Owner, &start()));
		assert!(!approved.covers(
			&Step::Agent("desk".into()),
			&Observation::new(None, Some(Change::Control(None)))
		));
		Ok(())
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
			run.observe(&key, Observation::new(None, Some(change)));
			assert_eq!(run.approve(&Scope::One(seat.clone())).is_some(), allowed);
		}
		Ok(())
	}
	#[test]
	fn approval_binds_resource_identity_and_parameters_even_with_identical_copy() {
		let plan = |id: &str, digest| {
			Plan::from([
				(Step::Agent("a".into()), Observation::new(Some(id.into()), None)),
				(
					Step::Control("a".into(), "@shared".into()),
					Observation::new(None, Some(Change::Control(Some([digest; 32])))),
				),
			])
		};
		let original = plan("first", 1);
		assert!(approved(&original, &original, &Scope::Access));
		assert!(!approved(&original, &original, &Scope::Bots));
		assert!(!approved(&original, &plan("second", 1), &Scope::Access));
		assert!(!approved(&original, &plan("first", 2), &Scope::Access));
	}
}
