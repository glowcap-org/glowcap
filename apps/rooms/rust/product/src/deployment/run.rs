//! One request holds the deployment lease from target selection through
//! verification. Only a successful survey can produce an approved plan.
use super::{
	Baseline, Change, Observation, Result, Scope, Step, actions, admission, controller, host, inputs, live, lock,
	operation, report, reset, resources,
};
use controller::Controller;
use glowcap::{PendingWork, Runtime, RuntimeConfig, iroh};
use live::Deployment;
use report::{Publication, Report};
use reset::Progress;
use serde_json::{Value, json};
use std::path::Path;

pub(super) enum Caller<'a> {
	Reset(Option<&'a str>),
	Host {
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
	version: [u8; 32],
	actions: actions::Plan,
	pub grants: Vec<admission::Grant>,
}
pub(super) struct Approved(actions::Plan);
impl Approved {
	pub fn covers(&self, key: &Step, live: &Observation) -> bool {
		self.0.get(key).is_some_and(|before| before.covers(live))
	}
}
pub(super) struct Run<'a> {
	caller: Caller<'a>,
	controller: &'a Controller,
	offer: Offer,
	pub report: Report,
}
impl<'a> Run<'a> {
	pub fn new(controller: &'a Controller, caller: Caller<'a>) -> Result<Self> {
		Ok(Self {
			caller,
			controller,
			offer: Offer {
				revision: operation()?,
				..Offer::default()
			},
			report: Report::default(),
		})
	}
	pub fn target(
		&mut self,
		root: &Path,
		cfg: &Baseline,
		dependencies: resources::Dependencies,
	) -> Result<inputs::Inputs> {
		let generation = self.report.target(cfg, dependencies)?;
		let inputs = inputs::Inputs::capture(root, cfg, generation, matches!(self.caller, Caller::Reset(_)))?;
		if let Caller::Operator { before, .. } = self.caller
			&& before.version != inputs.version
		{
			return Err("deployment inputs changed since review".into());
		}
		if matches!(self.caller, Caller::Observe | Caller::Host { .. }) {
			self.offer.grants = admission::declarations(cfg, generation);
		}
		self.offer.version = inputs.version;
		Ok(inputs)
	}
	pub fn observe(&mut self, key: &Step, obs: Observation) {
		self.report.observe(key, &obs);
		self.offer.actions.insert(key.clone(), obs);
	}
	pub fn admission(&self) -> bool {
		matches!(self.caller, Caller::Admission { .. })
	}
	fn approve(&mut self) -> Option<Approved> {
		if self.report.failed {
			return None;
		}
		let actions = &self.offer.actions;
		let authorized = match self.caller {
			Caller::Host { apply: true, .. } | Caller::Reset(Some(_)) => true,
			Caller::Host { apply: false, .. } | Caller::Reset(None) | Caller::Observe => return None,
			Caller::Admission { seat, .. } => actions
				.iter()
				.all(|(k, v)| v.changes.is_empty() || k == seat && v.changes == [Change::Seat]),
			Caller::Operator { before, node } => actions::approved(&before.actions, actions, node),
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
	pub fn before(&mut self, key: &Step) -> Result<()> {
		if let Caller::Operator { before, node } = self.caller {
			self.report.working(key)?;
			let mut view = self.report.view(
				&self.offer.revision,
				Publication::Applying {
					request: &before.revision,
					node,
				},
			);
			self.controller.publish(&mut view)?;
			self.controller.boundary(&self.offer.revision)?;
		}
		Ok(())
	}
	pub fn finish(self, root: &Path) -> Result<(Value, Offer)> {
		let publication = match self.caller {
			Caller::Observe => Publication::Review,
			Caller::Operator { .. } => Publication::Closed,
			_ => Publication::Detail,
		};
		let mut report = self.report.view(&self.offer.revision, publication);
		if matches!(self.caller, Caller::Host { .. }) {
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
		let _locks = lock(root, maintenance)?;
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
			Caller::Operator { node, .. } => Scope::Row(node),
			Caller::Host { node, .. } => Scope::host(node),
			Caller::Observe | Caller::Reset(_) => Scope::All,
		};
		let resources::Schedule { layers, dependencies } = cfg.schedule(scope)?;
		let mut inputs = self.target(root, &cfg, dependencies)?;
		if let (Caller::Reset(confirm), Some(lease)) = (&self.caller, writer.as_ref()) {
			let inventory = reset::Inventory::read(lease, &cfg, &mut inputs).await?;
			if let Some(digest) = confirm {
				let image = inventory.teardown(digest).await?;
				lease.cli(&["up"], &["--image", &image]).await?;
			} else {
				return Ok(Some(inventory.preview(&cfg)?));
			}
		}
		let provider = iroh::provider(rooms_platform::serving::iroh_config(iroh::Reachability::Discovery));
		let host = glowcap::Host::with_options(rooms_glowcap::host_options())?;
		let rt = Runtime::open(RuntimeConfig::providers([provider]).adopt_host(&host)).await?;
		let deployment = Deployment {
			root,
			cfg: &cfg,
			inputs: &inputs,
			rt: &rt,
		};
		let result = deployment.survey(&layers, self).await;
		if result.is_ok()
			&& let Some(lease) = &writer
			&& let Some(approved) = self.approve()
		{
			deployment.apply(lease, &layers, self, approved).await;
		}
		rt.close(PendingWork::Cancel).await?;
		result?;
		let completes_reset = match self.caller {
			Caller::Reset(Some(_)) => true,
			Caller::Host {
				apply: true,
				node: None,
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
			"Check the configuration and deployment directory.",
		),
	}
	run.finish(root)
}

#[cfg(test)]
mod tests {
	use super::*;
	use std::os::unix::net::UnixDatagram;

	#[test]
	fn a_review_cannot_grow_during_execution() -> Result<()> {
		let controller = Controller::fixture(Default::default(), UnixDatagram::unbound()?);
		let mut survey = Run::new(&controller, Caller::Observe)?;
		let start = || Observation::new(None, vec![Change::Start]);
		survey.observe(&Step::Agent("desk".into()), start());
		assert!(survey.approve().is_none());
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
		assert!(repair.approve().is_none());

		let mut repair = Run::new(&controller, caller())?;
		repair.observe(&Step::Agent("desk".into()), start());
		let approved = repair.approve().unwrap();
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
	fn a_room_grant_can_only_approve_its_own_seat() -> Result<()> {
		let controller = Controller::fixture(Default::default(), UnixDatagram::unbound()?);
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
			assert_eq!(run.approve().is_some(), allowed);
		}
		Ok(())
	}
}
