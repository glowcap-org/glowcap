use super::{Baseline, Path, Result, Value, baseline, host, live, reset};

/// Only the local controller socket accepts destructive host requests. The
/// child rechecks storage and binds confirmation to this exact saved target.
pub(super) async fn run(
	provider: &impl super::Provider,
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
	if !matches!(target.bots.get(name), Some(baseline::Member::Removed {})) {
		return Err("Mark this bot removed in the saved target before requesting deletion.".into());
	}
	let generation = target.generation()?;
	if confirm.is_some_and(|value| value.len() != 64 || !value.bytes().all(|c| c.is_ascii_hexdigit())) {
		return Err("Use the digest from this preview.".into());
	}
	if !release {
		return provider.remove(&writer, name, &generation, confirm).await;
	}
	let target = provider.release_target(&writer, name, &generation).await?;
	if let Some(crate::deployment::provider::RetiringAgent::Running(agent)) = &target.agent {
		live::idle(provider, agent).await?;
	}
	live::release(name, provider, &writer, &target, confirm).await
}
