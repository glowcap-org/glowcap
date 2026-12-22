//! Docker Compose owns image selection, workspace layout and the installed CLI contract.
mod checkout;
mod compose;
mod inputs;
mod provider;
mod reset;
use super::{Baseline, Fault, Result, Writer, directory, operation, profile, write};
use crate::deployment::provider::*;
use serde_json::{Value, json};
use std::{
	collections::BTreeMap,
	path::{Path, PathBuf},
	process::Stdio,
	sync::Arc,
	time::Duration,
};
use tokio::{io::AsyncReadExt, process::Command};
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
async fn docker(args: &[&str]) -> Result<String> {
	docker_command(Stdio::null(), args).await
}
async fn docker_command(stdin: Stdio, args: &[&str]) -> Result<String> {
	let (success, bytes) = run(Command::new("docker").stdin(stdin).args(args), true, 60).await?;
	if !success {
		return Err("Docker request failed. Check deployment status.".into());
	}
	let mut output = String::from_utf8(bytes)?;
	output.truncate(output.trim_end().len());
	Ok(output)
}
mod processes;
pub(in crate::deployment) use processes::Docker;
use processes::member_project;

impl Writer<'_> {
	async fn docker(&self, args: &[&str]) -> Result<String> {
		docker_command(self.lease.try_clone()?.into(), args).await
	}
	async fn bots(&self, action: &str, names: &[&str]) -> Result<()> {
		self.cli(&["bots", action], names).await?;
		Ok(())
	}
	async fn cli(&self, command: &[&str], args: &[&str]) -> Result<Vec<u8>> {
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
