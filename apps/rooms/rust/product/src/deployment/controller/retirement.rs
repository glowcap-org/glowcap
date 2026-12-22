use super::{Baseline, Path, Result, Value, baseline, host, live, reset};

/// Only the local controller socket accepts destructive host requests. The
/// child rechecks storage and binds confirmation to this exact saved target.
pub(super) async fn run(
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
	let mut args = vec![name, "--generation", &generation];
	if let Some(value) = confirm {
		if value.len() != 64 || !value.bytes().all(|c| c.is_ascii_hexdigit()) {
			return Err("Use the digest from the removal preview.".into());
		}
		if !release {
			args.extend(["--confirm", value]);
		}
	}
	let reply: Value = serde_json::from_slice(&writer.cli(&["retire"], &args).await?)?;
	if !release || reply["ok"] != true {
		return Ok(reply);
	}
	let session = host::Processes::default()
		.member(&root.join("bots").join(name), "member-session")
		.await?
		.ok_or("Release needs the original member session running. Check deployment bots status.")?;
	if reply["removal"]["services"]["session"] != session {
		return Err("The member session changed. Preview again.".into());
	}
	let journal = root.join("bots").join(name).join("release.json");
	live::release(name, &session, &journal, &reply, confirm).await
}
