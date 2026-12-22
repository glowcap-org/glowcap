//! Host effects. Only this adapter invokes Docker and the installed product CLI.
mod checkout;
pub(super) mod inputs;
mod registration;
pub(super) mod reset;
pub(crate) use registration::Registration;

use super::{Fault, Result, baseline, operation};
use baseline::{Baseline, profile};
use serde_json::{Value, json};
use std::{
	collections::BTreeMap,
	fs::File,
	path::{Path, PathBuf},
	process::Stdio,
	sync::Arc,
	time::Duration,
};

use tokio::{io::AsyncReadExt, process::Command};

/// A missing directory can be initialized. An existing entry must be
/// a directory in its own right, including when its parent was just created.
fn directory(path: &Path) -> Result<()> {
	match path.symlink_metadata() {
		Ok(meta) if meta.is_dir() => Ok(()),
		Ok(_) => Err("expected an unlinked deployment directory".into()),
		Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(()),
		Err(e) => Err(e.into()),
	}
}
pub(super) fn lock(root: &Path, maintenance: Option<&Path>) -> Result<(Option<std::fs::File>, std::fs::File)> {
	let guard = maintenance
		.map(|p| -> Result<_> {
			let file = std::fs::File::open(p)?;
			file.try_lock().map_err(|_| "Host maintenance in progress")?;
			Ok(file)
		})
		.transpose()?;
	let lock = std::fs::File::open(root)?;
	lock.try_lock().map_err(|_| "another configuration is in progress")?;
	Ok((guard, lock))
}
pub(super) fn retire_view(root: &Path) -> Result<()> {
	use std::fs;
	let view = root.join("console/view");
	match fs::remove_file(view.join("status.json")) {
		Ok(()) => fs::File::open(view)?.sync_all()?,
		Err(e) if e.kind() == std::io::ErrorKind::NotFound => (),
		Err(e) => return Err(e.into()),
	}
	Ok(())
}

/// Docker can report data supplied by an agent container. Bound the
/// response before parsing and never forward private diagnostics.
async fn run(cmd: &mut Command, capture: bool, seconds: u64) -> Result<(bool, Vec<u8>)> {
	const MAX: u64 = 4 * 1024 * 1024;
	tokio::time::timeout(Duration::from_secs(seconds), async {
		let mut child = cmd
			.kill_on_drop(true)
			.stdout(if capture { Stdio::piped() } else { Stdio::null() })
			.stderr(Stdio::null())
			.spawn()?;
		let mut bytes = Vec::new();
		if let Some(out) = child.stdout.take() {
			out.take(MAX + 1).read_to_end(&mut bytes).await?;
			if bytes.len() as u64 > MAX {
				return Err("Deployment command response exceeds 4 MiB".into());
			}
		}
		Ok((child.wait().await?.success(), bytes))
	})
	.await?
}
pub(super) async fn docker(args: &[&str]) -> Result<String> {
	let (success, bytes) = run(Command::new("docker").stdin(Stdio::null()).args(args), true, 60).await?;
	if !success {
		return Err("Docker request failed. Check deployment status.".into());
	}
	let mut output = String::from_utf8(bytes)?;
	output.truncate(output.trim_end().len());
	Ok(output)
}
mod processes;
pub(super) use processes::{Processes, member_project};

/// The same open file description stays locked across the entire mutation.
/// Child CLI calls inherit it on stdin, including after a parent interruption.
pub(super) struct Writer<'a> {
	pub root: &'a Path,
	lease: File,
}
impl<'a> Writer<'a> {
	pub fn acquire(root: &'a Path) -> Result<Self> {
		let path = root.join("lock");
		if path.is_symlink() {
			return Err("linked deployment lock".into());
		}
		let lease = File::options()
			.read(true)
			.write(true)
			.create(true)
			.truncate(false)
			.open(path)?;
		lease.try_lock().map_err(|_| "another deployment operation is active")?;
		Ok(Self { root, lease })
	}
	pub async fn bots(&self, action: &str, names: &[&str]) -> Result<()> {
		self.cli(&["bots", action], names).await?;
		Ok(())
	}
	pub async fn cli(&self, command: &[&str], args: &[&str]) -> Result<Vec<u8>> {
		cli(self.root, self.lease.try_clone()?.into(), command, args, 1800).await
	}
}
async fn cli(root: &Path, stdin: Stdio, command: &[&str], args: &[&str], seconds: u64) -> Result<Vec<u8>> {
	let executable = std::env::current_exe()?;
	let cli = executable
		.parent()
		.and_then(Path::parent)
		.ok_or("missing installation")?
		.join("bin/glowcap");
	let (success, bytes) = run(
		Command::new(cli)
			.args(["apps", "rooms", "deployment"])
			.args(command)
			.arg("--dir")
			.arg(root)
			.stdin(stdin)
			.args(args),
		command == ["inventory"] || command == ["retire"],
		seconds,
	)
	.await?;
	if !success {
		return Err(format!(
			"Deployment {} failed. Inspect its configuration and Docker status.",
			command.join(" ")
		)
		.into());
	}
	Ok(bytes)
}

#[derive(serde::Deserialize)]
pub(super) struct Remaining {
	active: bool,
	pub reason: String,
}
type Removals = BTreeMap<String, Option<Remaining>>;

fn decode_removals(names: &[Arc<str>], data: &[u8]) -> Result<Removals> {
	let rows: Removals = serde_json::from_slice(data)?;
	if names.len() != rows.len() || names.iter().any(|name| !rows.contains_key(name.as_ref())) {
		return Err("Removal inventory does not match the requested bots".into());
	}
	Ok(rows)
}
/// Reuse the host's project and volume checks once for the whole survey.
/// This inventory has no writer lease and no authority to tear anything down.
pub(super) async fn removals(root: &Path, names: &[Arc<str>]) -> Result<Removals> {
	if names.is_empty() {
		return Ok(Removals::new());
	}
	let args: Vec<_> = names.iter().flat_map(|name| ["--removed", name.as_ref()]).collect();
	let bytes = cli(root, Stdio::null(), &["inventory"], &args, 60).await?;
	decode_removals(names, &bytes)
}
/// Only the local controller socket accepts destructive host requests. The
/// child rechecks storage and binds confirmation to this exact saved target.
pub(super) async fn remove(
	root: &Path,
	maintenance: Option<&Path>,
	name: &str,
	confirm: Option<&str>,
) -> Result<Value> {
	let _locks = lock(root, maintenance)?;
	let writer = Writer::acquire(root)?;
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
		args.extend(["--confirm", value]);
	}
	let reply = writer.cli(&["retire"], &args).await?;
	Ok(serde_json::from_slice(&reply)?)
}

pub(super) fn write(path: &Path, bytes: &[u8]) -> Result<()> {
	let parent = path.parent().ok_or("no parent")?;
	let name = path.file_name().and_then(|s| s.to_str()).ok_or("invalid name")?;
	rooms_platform::storage::atomic::replace_at(parent, name, [bytes])
		.map_err(|e| Fault::Foreign(format!("writing {name}: {e:?}").into()))?;
	Ok(())
}

#[cfg(test)]
mod tests {
	use super::*;
	#[tokio::test]
	async fn a_response_past_the_bound_fails_instead_of_returning_a_prefix() -> Result<()> {
		let result = run(Command::new("head").args(["-c", "4194305", "/dev/zero"]), true, 10).await;
		assert!(matches!(result,Err(Fault::Said(reason)) if reason.contains("4 MiB")));
		Ok(())
	}
}
