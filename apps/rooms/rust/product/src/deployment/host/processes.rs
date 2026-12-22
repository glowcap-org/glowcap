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
}
type Inventory = BTreeMap<PathBuf, BTreeMap<String, Option<Process>>>;

#[derive(Default)]
pub(in super::super) struct Processes(Option<Inventory>);
impl Processes {
	pub async fn snapshot(root: &Path) -> Result<Self> {
		Ok(Self(Some(parse(&docker(PS).await?, &root.canonicalize()?)?)))
	}
	pub fn cached(&self) -> bool {
		self.0.is_some()
	}
	pub async fn find(&self, path: &Path, kind: &str) -> Result<Option<String>> {
		if matches!(kind, "bot" | "member-session")
			&& (path.is_symlink() || path.parent().is_some_and(Path::is_symlink))
		{
			return Err("expected a private member directory".into());
		}
		if !path.try_exists()? {
			return Ok(None);
		}
		let path = path.canonicalize()?;
		let fresh;
		let inventory = match &self.0 {
			Some(view) => view,
			None => {
				let filter = format!("label=com.docker.compose.project.working_dir={}", path.display());
				let mut args = PS.to_vec();
				args.extend(["--filter", &filter]);
				fresh = parse(&docker(&args).await?, &path)?;
				&fresh
			}
		};
		selected(inventory, &path, kind)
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
fn selected(inventory: &Inventory, path: &Path, kind: &str) -> Result<Option<String>> {
	let Some(row) = inventory.get(path).and_then(|rows| rows.get(kind)) else {
		return Ok(None);
	};
	let p = row.as_ref().ok_or("multiple running containers for the same service")?;
	if p.id.len() != 64 || !p.id.bytes().all(|b| b.is_ascii_hexdigit()) {
		return Err("invalid container identity".into());
	}
	if matches!(kind, "bot" | "member-session") && member_project(path)?.as_ref() != Some(&p.project) {
		return Err("running member belongs to a different Compose project".into());
	}
	if !p.healthy {
		return Err(format!("{kind} is not healthy. Check its health and logs").into());
	}
	Ok(Some(p.id.clone()))
}

#[cfg(test)]
mod tests {
	use super::*;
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
		let reviewed = Observation::new(member_project(&path)?, vec![]);
		std::fs::write(path.join("project-id"), "c".repeat(32))?;
		assert!(!reviewed.covers(&Observation::new(member_project(&path)?, vec![])));
		assert!(selected(&inventory, &path, "bot").is_err());
		std::fs::remove_dir_all(root)?;
		Ok(())
	}
}
