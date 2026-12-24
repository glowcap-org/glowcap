use super::{Baseline, Path, Provider, Result, Value, baseline, host, live, reset};
use crate::deployment::{
	live::{Departure, Deployment, ReleaseOutcome},
	provider::{Release, Removal, RetiringAgent},
};
use serde::Serialize;

/// Only the local controller socket accepts destructive host requests. The
/// child rechecks storage and binds confirmation to this exact saved target.
pub(super) async fn run(
	provider: &impl Provider,
	root: &Path,
	maintenance: Option<&Path>,
	name: &str,
	confirm: Option<&str>,
	release: bool,
) -> Result<Value> {
	let _locks = host::lock(root, maintenance)?;
	let writer = host::Writer::acquire(root)?;
	match reset::Progress::read(root)? {
		reset::Progress::Interrupted => return Err(reset::INTERRUPTED.into()),
		reset::Progress::Rebuilding => return Err(reset::REBUILD.into()),
		reset::Progress::Idle => {}
	}
	let target = Baseline::saved(root)?.ok_or("Register a target before removing a bot.")?;
	target.validate()?;
	let mut managed = host::Managed::read(root)?;
	if !managed
		.retirements(&target, &baseline::Scope::All)
		.iter()
		.any(|key| key.as_ref() == name)
	{
		return Err("Omit a managed bot or explicitly mark the bot removed in the saved target first.".into());
	}
	let generation = target.generation()?;
	if confirm.is_some_and(|value| value.len() != 64 || !value.bytes().all(|c| c.is_ascii_hexdigit())) {
		return Err("Use the digest from this preview.".into());
	}
	if !release {
		let mut reply = provider.remove(&writer, name, &generation, None).await?;
		if let Some(project) = reply["removal"]["project"].as_str() {
			managed.verify(name, project)?;
			if confirm.is_some() {
				reply = provider.remove(&writer, name, &generation, confirm).await?;
			}
		}
		if confirm.is_some() && reply["removed"] == name {
			managed.forget(&writer, &[name.into()])?;
		}
		if let Some(object) = reply.as_object_mut() {
			object.remove("afterStop");
		}
		return Ok(reply);
	}
	let target = provider.release_target(&writer, name, &generation).await?;
	managed.verify(name, &target.project)?;
	if let Some(RetiringAgent::Running(agent)) = &target.agent {
		live::idle(provider, agent).await?;
	}
	let (_host, rt) = live::runtime(provider).await?;
	let result = live::release(&rt, name, provider, &writer, &target, confirm).await;
	rt.close(glowcap::PendingWork::Cancel).await?;
	Ok(result?.reply(name, &target.project))
}

#[derive(Serialize)]
pub(super) struct Destroy {
	pub bot: String,
	#[serde(flatten)]
	local: Removal,
	#[serde(flatten)]
	departure: Departure,
	#[serde(skip)]
	release: Option<Release>,
}
impl Destroy {
	pub fn identity(&self) -> (&str, Option<&str>, &str, &str) {
		(
			&self.bot,
			self.release.as_ref().map(|_| self.departure.digest.as_str()),
			&self.local.confirm,
			&self.local.after_stop,
		)
	}
	pub async fn review(
		deployment: &Deployment<'_, impl Provider>,
		writer: &host::Writer<'_>,
		name: &str,
		generation: &str,
		managed: &host::Managed,
	) -> Result<Self> {
		let provider = deployment.provider;
		let local = provider.preview_removal(writer, name, generation).await?;
		managed.verify(name, &local.project)?;
		let mut action = Self {
			bot: name.to_owned(),
			local,
			departure: Departure::default(),
			release: None,
		};
		let Some(session) = &action.local.running.session else {
			return Ok(action);
		};
		let target = provider.release_target(writer, name, generation).await?;
		let agent = target.agent.as_ref().map(|agent| match agent {
			RetiringAgent::Running(id) | RetiringAgent::Restarting(id) => id,
		});
		if action.local.project != target.project
			|| session != &target.session
			|| action.local.running.agent.as_ref() != agent
		{
			return Err("The member session or agent changed during review.".into());
		}
		if let Some(RetiringAgent::Running(agent)) = &target.agent {
			live::idle(provider, agent).await?;
		}
		let ReleaseOutcome::Preview(plan) = live::release(deployment.rt, name, provider, writer, &target, None).await?
		else {
			return Err("Finish the interrupted departure with --release first.".into());
		};
		action.departure = plan;
		action.release = Some(target);
		Ok(action)
	}
	pub fn describe(&self) -> Vec<String> {
		let mut lines = vec![format!("Project {}", self.local.project)];
		self.departure.describe(&mut lines);
		if self.local.verify_session {
			lines.push("Verify the stopped session has no memberships or issued access before deleting data".into());
		}
		for volume in &self.local.volumes {
			lines.push(format!("Delete volume {volume}"));
		}
		for project in &self.local.workspaces {
			lines.push(format!("Delete working copy {project} and its edits"));
		}
		lines.push(format!("Delete {}", self.local.directory));
		lines
	}

	pub async fn perform(
		&self,
		deployment: &Deployment<'_, impl Provider>,
		writer: &host::Writer<'_>,
		generation: &str,
	) -> Result<()> {
		let provider = deployment.provider;
		let name = &self.bot;
		if let Some(target) = &self.release {
			if provider.preview_removal(writer, name, generation).await?.confirm != self.local.confirm {
				return Err("Storage changed before release. Review a new plan.".into());
			}
			let reply = live::release(
				deployment.rt,
				name,
				provider,
				writer,
				target,
				Some(&self.departure.digest),
			)
			.await?;
			if !matches!(reply, ReleaseOutcome::Released(..)) {
				return Err("Release did not finish.".into());
			}
		}
		// The adapter rechecks all identities before deleting anything.
		provider
			.finish_removal(writer, name, generation, &self.local.after_stop)
			.await
	}
}
