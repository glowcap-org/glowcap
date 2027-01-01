//! A survey reads Compose service identity and health once. A writer makes a
//! fresh, directory-scoped query every time it checks a precondition.
use super::*;
use std::collections::BTreeMap;

const FORMAT: &str = r#"[{{json .ID}},{{json .State}},{{json .HealthStatus}},{{json (.Label "com.docker.compose.project.working_dir")}},{{json (.Label "com.docker.compose.project")}},{{json (.Label "com.docker.compose.service")}}]"#;
const PS: &[&str] = &[
	"ps",
	"--no-trunc",
	"--filter",
	"label=com.docker.compose.oneoff=False",
	"--format",
	FORMAT,
];

struct Process {
	id: String,
	project: String,
	healthy: bool,
	restarting: bool,
}
type Services = BTreeMap<String, Option<Process>>;
type Inventory = BTreeMap<PathBuf, Services>;

pub(super) struct Project<'a> {
	pub(super) name: &'a str,
	services: &'a Services,
}

#[derive(Default)]
pub(in crate::deployment) struct Docker(Option<Inventory>);
impl Docker {
	pub(super) async fn inventory(root: &Path) -> Result<Self> {
		Ok(Self(Some(parse(&docker(PS).await?, &root.canonicalize()?)?)))
	}
	pub(super) fn is_snapshot(&self) -> bool {
		self.0.is_some()
	}
	// Resolve related services from one Docker response. A writer never
	// reuses that response across checks.
	pub(super) async fn base_ids(&self, root: &Path) -> Result<(String, String)> {
		let root = root.canonicalize()?;
		self.query(&root, |inventory| {
			let base = Project {
				name: "glowcap-rooms",
				services: inventory.get(&root).ok_or("shared session is down")?,
			};
			let session = base.selected("session")?.ok_or("shared session is down")?;
			let directory = base.selected("directory")?.ok_or("directory is down")?;
			Ok((session, directory))
		})
		.await
	}
	pub(super) async fn member<T: Default>(
		&self,
		root: &Path,
		key: &str,
		select: impl FnOnce(Project<'_>) -> Result<T>,
	) -> Result<T> {
		// Compose labels survive deletion of the host files. Only an empty
		// inventory establishes absence. A surviving service needs its owner.
		let bots = root.canonicalize()?.join("bots");
		directory(&bots)?;
		let path = bots.join(key);
		directory(&path)?;
		self.query(&path, |inventory| {
			let Some(services) = inventory.get(&path) else {
				return Ok(T::default());
			};
			let name = member_project(&path)?.ok_or(
				"Running services have no member project identity. The host administrator can check the deployment directory.",
			)?;
			select(Project { name: &name, services })
		})
		.await
	}
	async fn query<T>(&self, path: &Path, select: impl FnOnce(&Inventory) -> Result<T>) -> Result<T> {
		let fresh;
		let inventory = match &self.0 {
			Some(view) => view,
			None => {
				let filter = format!("label=com.docker.compose.project.working_dir={}", path.display());
				let mut args = PS.to_vec();
				args.extend(["--filter", &filter]);
				fresh = parse(&docker(&args).await?, path)?;
				&fresh
			}
		};
		select(inventory)
	}
}

fn parse(rows: &str, root: &Path) -> Result<Inventory> {
	let mut inventory = Inventory::new();
	let bots = root.join("bots");
	for line in rows.lines() {
		let [id, state, health, directory, project, kind]: [String; 6] = serde_json::from_str(line)?;
		let path = PathBuf::from(directory);
		if path != root && path.parent() != Some(bots.as_path()) {
			continue;
		}
		let process = Process {
			id,
			project,
			healthy: state == "running" && health == "healthy",
			restarting: state == "restarting",
		};
		inventory
			.entry(path)
			.or_default()
			.entry(kind)
			.and_modify(|v| *v = None)
			.or_insert(Some(process));
	}
	Ok(inventory)
}
/// A stopped session still belongs to a particular Compose project.
pub(in super::super) fn member_project(path: &Path) -> Result<Option<String>> {
	let file = path.join("project-id");
	if file.is_symlink() {
		return Err("expected a private member project identity".into());
	}
	let Some(key) = rooms_platform::storage::read(&file, 32)? else {
		return Ok(None);
	};
	if key.len() != 32 || !key.iter().all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase()) {
		return Err("invalid member project identity".into());
	}
	let name = path
		.file_name()
		.and_then(|s| s.to_str())
		.ok_or("invalid member directory")?;
	Ok(Some(format!("glowcap-member-{name}-{}", std::str::from_utf8(&key)?)))
}
impl Project<'_> {
	pub(super) fn selected(&self, kind: &'static str) -> Result<Option<String>> {
		let Some(p) = self.process(kind)? else { return Ok(None) };
		if !p.healthy {
			return Err(Fault::Said(format!(
				"The {kind} service is unhealthy. Its logs on the host say why"
			)));
		}
		Ok(Some(p.id.clone()))
	}
	// Revoking the agent’s own access can turn readiness off halfway
	// through release. The controller still requires a live idle report.
	pub(super) fn retiring_agent(&self) -> Result<Option<RetiringAgent>> {
		Ok(self.process("bot")?.map(|p| {
			let id = AgentId(p.id.clone());
			if p.restarting {
				RetiringAgent::Restarting(id)
			} else {
				RetiringAgent::Running(id)
			}
		}))
	}
	fn process(&self, kind: &'static str) -> Result<Option<&Process>> {
		let Some(row) = self.services.get(kind) else {
			return Ok(None);
		};
		let p = row.as_ref().ok_or("multiple running containers for the same service")?;
		if p.id.len() != 64 || !p.id.bytes().all(|b| b.is_ascii_hexdigit()) {
			return Err("invalid container identity".into());
		}
		if self.name != p.project {
			return Err("service belongs to a different Compose project".into());
		}
		Ok(Some(p))
	}
}

#[cfg(test)]
mod tests {
	use super::*;
	#[tokio::test]
	async fn base_requires_both_healthy_services_in_the_rooms_project() -> Result<()> {
		let root = std::env::temp_dir().canonicalize()?;
		let row = |kind, project, health| json!(["a".repeat(64), "running", health, root, project, kind]);
		let session = row("session", "glowcap-rooms", "healthy");
		let pair =
			|directory| -> Result<Docker> { Ok(Docker(Some(parse(&format!("{session}\n{directory}"), &root)?))) };
		let valid = row("directory", "glowcap-rooms", "healthy");
		assert!(pair(valid)?.base(&root).await.is_ok());
		let foreign = row("directory", "other", "healthy");
		assert!(pair(foreign)?.base(&root).await.is_err());
		let ill = row("directory", "glowcap-rooms", "unhealthy");
		let error = pair(ill)?.base(&root).await.unwrap_err();
		assert_eq!(
			error.shown(),
			Some("The directory service is unhealthy. Its logs on the host say why")
		);
		Ok(())
	}
	#[tokio::test]
	async fn service_identity_includes_project_directory_and_service() -> Result<()> {
		let root = std::env::temp_dir().canonicalize()?.join(operation()?);
		let path = root.join("bots/desk");
		std::fs::create_dir_all(&path)?;
		let key = "a".repeat(32);
		std::fs::write(path.join("project-id"), &key)?;
		let id = "b".repeat(64);
		let row = json!([
			id,
			"running",
			"healthy",
			path,
			format!("glowcap-member-desk-{key}"),
			"bot"
		])
		.to_string();
		let session = json!([
			"d".repeat(64),
			"running",
			"healthy",
			path,
			format!("glowcap-member-desk-{key}"),
			"member-session"
		]);
		let pair = format!("{row}\n{session}");
		let docker = Docker(Some(parse(&pair, &root)?));
		let running = docker.running(&root, "desk").await?;
		assert_eq!(running.agent.map(|a| a.0), Some(id));
		assert_eq!(running.session.map(|s| s.0), Some("d".repeat(64)));
		let partial = Docker(Some(parse(&row, &path)?));
		assert!(partial.running(&root, "desk").await?.session.is_none());
		let duplicate = Docker(Some(parse(&format!("{row}\n{row}"), &root)?));
		assert!(duplicate.agent(&root, "desk").await.is_err());
		std::fs::write(path.join("project-id"), "c".repeat(32))?;
		assert!(docker.agent(&root, "desk").await.is_err());
		std::fs::remove_dir_all(&path)?;
		for inventory in [parse(&pair, &root)?, parse(&pair, &path)?] {
			let orphan = Docker(Some(inventory));
			assert!(orphan.running(&root, "desk").await.is_err());
		}
		assert!(Docker(Some(Inventory::new())).running(&root, "desk").await?.empty());
		std::fs::remove_dir_all(root)?;
		Ok(())
	}
}
