//! Host effects. Only this adapter invokes Docker and the installed product CLI.
use super::*;
pub(super) async fn docker(args: &[&str]) -> Result<String> {
	let out = tokio::time::timeout(
		Duration::from_secs(60),
		tokio::process::Command::new("docker")
			.args(args)
			.kill_on_drop(true)
			.output(),
	)
	.await??;
	if !out.status.success() {
		return Err("Docker request failed. Check deployment status.".into());
	}
	Ok(String::from_utf8(out.stdout)?.trim().to_owned())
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
	let result = tokio::time::timeout(
		Duration::from_secs(1800),
		tokio::process::Command::new(cli)
			.args(["apps", "rooms", "deployment"])
			.args(command)
			.arg("--dir")
			.arg(root)
			.args(args)
			.kill_on_drop(true)
			.stdout(if command == ["inventory"] {
				std::process::Stdio::piped()
			} else {
				std::process::Stdio::null()
			})
			.stderr(std::process::Stdio::null())
			.output(),
	)
	.await??;
	if !result.status.success() {
		return Err(format!(
			"Deployment {} failed. Inspect its configuration and Docker status.",
			command.join(" ")
		)
		.into());
	}
	Ok(result.stdout)
}
pub(super) fn write(path: &Path, bytes: &[u8]) -> Result<()> {
	let parent = path.parent().ok_or("no parent")?;
	let name = path.file_name().and_then(|s| s.to_str()).ok_or("invalid name")?;
	rooms_platform::storage::atomic::replace_at(parent, name, [bytes])
		.map_err(|e| Fault::Foreign(format!("writing {name}: {e:?}").into()))?;
	Ok(())
}
