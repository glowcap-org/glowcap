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

pub(super) struct Process {
	id: String,
	project: String,
	healthy: bool,
}
type Inventory = BTreeMap<PathBuf, BTreeMap<String, Option<Process>>>;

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
			let session = selected(inventory, &root, "session")?.ok_or("shared session is down")?;
			let directory = selected(inventory, &root, "directory")?.ok_or("directory is down")?;
			Ok((session, directory))
		})
		.await
	}
	pub(super) async fn member<T: Default>(
		&self,
		root: &Path,
		key: &str,
		select: impl FnOnce(&Inventory, &Path) -> Result<T>,
	) -> Result<T> {
		let path = root.join("bots").join(key);
		let path = path.as_path();
		directory(path.parent().ok_or("missing member directory")?)?;
		directory(path)?;
		if !path.try_exists()? {
			return Ok(T::default());
		}
		let path = path.canonicalize()?;
		self.query(&path, |inventory| select(inventory, &path)).await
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
	for line in rows.lines() {
		let [id, state, health, directory, project, kind]: [String; 6] = serde_json::from_str(line)?;
		let path = PathBuf::from(directory);
		if path != root && path.parent().and_then(Path::parent) != Some(root) {
			continue;
		}
		let process = Process {
			id,
			project,
			healthy: state == "running" && health == "healthy",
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
pub(super) fn selected(inventory: &Inventory, path: &Path, kind: &'static str) -> Result<Option<String>> {
	let Some(row) = inventory.get(path).and_then(|rows| rows.get(kind)) else {
		return Ok(None);
	};
	let p = row.as_ref().ok_or("multiple running containers for the same service")?;
	if p.id.len() != 64 || !p.id.bytes().all(|b| b.is_ascii_hexdigit()) {
		return Err("invalid container identity".into());
	}
	let owned = match kind {
		"session" | "directory" => p.project == "glowcap-rooms",
		"bot" | "member-session" => member_project(path)?.as_ref() == Some(&p.project),
		_ => false,
	};
	if !owned {
		return Err("service belongs to a different Compose project".into());
	}
	if !p.healthy {
		return Err(Fault::Said(format!("The {kind} service is unhealthy. Check its logs")));
	}
	Ok(Some(p.id.clone()))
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
			Some("The directory service is unhealthy. Check its logs")
		);
		Ok(())
	}
	#[test]
	fn service_identity_includes_project_directory_and_service() -> Result<()> {
		let root = std::env::temp_dir().join(operation()?);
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
		let inventory = parse(&row, &root)?;
		assert_eq!(selected(&inventory, &path, "bot")?, Some(id));
		assert_eq!(selected(&inventory, &path, "member-session")?, None);
		assert!(selected(&parse(&format!("{row}\n{row}"), &root)?, &path, "bot").is_err());
		let reviewed = member_project(&path)?;
		std::fs::write(path.join("project-id"), "c".repeat(32))?;
		assert_ne!(reviewed, member_project(&path)?);
		assert!(selected(&inventory, &path, "bot").is_err());
		std::fs::remove_dir_all(root)?;
		Ok(())
	}
}
