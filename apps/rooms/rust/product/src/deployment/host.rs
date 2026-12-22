//! Host effects. Only this adapter invokes Docker and the installed product CLI.
use super::*;
use std::process::Stdio;
use tokio::{io::AsyncReadExt, process::Command};

/// Docker can report data supplied by an agent container. Bound the
/// response before parsing and never forward private diagnostics.
async fn run(cmd: &mut Command, capture: bool, seconds: u64) -> Result<(bool, Vec<u8>)> {
	const MAX: u64 = 4 * 1024 * 1024;
	tokio::time::timeout(Duration::from_secs(seconds), async {
		let mut child = cmd
			.kill_on_drop(true)
			.stdin(Stdio::null())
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
	let (success, bytes) = run(Command::new("docker").args(args), true, 60).await?;
	if !success {
		return Err("Docker request failed. Check deployment status.".into());
	}
	let mut output = String::from_utf8(bytes)?;
	output.truncate(output.trim_end().len());
	Ok(output)
}
pub(super) async fn attach(rt: &Runtime, container: &str) -> Result<Space> {
	let link = docker(&[
		"exec",
		container,
		"/runtime/bin/glowcap",
		"apps",
		"rooms",
		"session",
		"ready",
		"--file=/run/rooms-session/use.sturdyref",
	])
	.await?;
	let parsed = glowcap::parse_sturdyref(&link, CaptpVersion::V1_0)?;
	let connection = rt.connect(&parsed.locator, ConnectOptions::default()).await?;
	let reference = connection.fetch(std::str::from_utf8(&parsed.swissnum)?).await?;
	Ok(Workspace::new(Client::new(connection, HostPlatform), reference))
}
pub(super) async fn find(path: &Path, kind: &str) -> Result<Option<String>> {
	if !path.try_exists()? {
		return Ok(None);
	}
	let path = path.canonicalize()?;
	let filter = format!("label=com.docker.compose.project.working_dir={}", path.display());
	let name = format!("label=com.docker.compose.service={kind}");
	let id = docker(&["ps", "--no-trunc", "-q", "--filter", &filter, "--filter", &name]).await?;
	if id.is_empty() {
		return Ok(None);
	}
	if id.len() != 64 || !id.bytes().all(|b| b.is_ascii_hexdigit()) {
		return Err(format!("expected one running {kind} for {}", path.display()).into());
	}
	let health = docker(&["inspect", "-f", "{{.State.Status}} {{.State.Health.Status}}", &id]).await?;
	if health != "running healthy" {
		return Err(format!("{kind} is {health}. Check its health and logs").into());
	}
	Ok(Some(id))
}

pub(super) async fn bots(root: &Path, action: &str, names: &[&str]) -> Result<()> {
	cli(root, &["bots", action], names).await?;
	Ok(())
}
pub(super) async fn cli(root: &Path, command: &[&str], args: &[&str]) -> Result<Vec<u8>> {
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
			.args(args),
		command == ["inventory"],
		1800,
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
