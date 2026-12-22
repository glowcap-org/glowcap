//! Host-only rebuild. The preview and confirmation both take the Compose
//! writer lease. No global prune, prefix matching or recursive host deletion.
mod archive;
use super::*;
use rooms_platform::storage;
use sha2::{Digest, Sha256};
use std::{collections::BTreeMap, fs};

#[derive(Deserialize, serde::Serialize)]
struct Mount {
	service: String,
	key: String,
	name: String,
}
#[derive(Deserialize, serde::Serialize)]
struct Container {
	owner: String,
	project: String,
	service: String,
	directory: PathBuf,
}
#[derive(Deserialize, serde::Serialize)]
struct Project {
	key: String,
	project: String,
	volumes: Vec<Mount>,
}
#[derive(Deserialize, serde::Serialize)]
struct Selection {
	projects: Vec<Project>,
	containers: BTreeMap<String, Container>,
}
#[derive(Default, Deserialize, serde::Serialize)]
struct Receipt {
	volumes: BTreeMap<String, String>,
	members: BTreeMap<String, archive::Member>,
	homes: BTreeMap<String, archive::Identity>,
}
pub(super) struct Inventory {
	lease: fs::File,
	selection: Selection,
	recovery: Receipt,
	receipts: Vec<PathBuf>,
	image: String,
	digest: String,
}
pub fn pending(root: &Path) -> PathBuf {
	root.join("console/reset-pending.json")
}
fn directory(path: &Path) -> Result<()> {
	if path.is_symlink() || path.try_exists()? && !path.is_dir() {
		return Err("reset requires private, unlinked deployment directories".into());
	}
	Ok(())
}
fn receipts(root: &Path) -> Result<Vec<PathBuf>> {
	let dir = root.join("baseline-rooms");
	directory(&dir)?;
	let mut paths = vec![];
	if dir.try_exists()? {
		for entry in fs::read_dir(dir)? {
			let entry = entry?;
			let name = entry.file_name();
			if !entry.file_type()?.is_file() || !name.as_encoded_bytes().iter().all(u8::is_ascii_hexdigit) {
				return Err("inspect unexpected entries under baseline-rooms before reset".into());
			}
			paths.push(entry.path());
		}
	}
	paths.sort();
	Ok(paths)
}
async fn inspect_volume(mount: &Mount, project: &str) -> Result<String> {
	let name = mount.name.as_str();
	let info = docker(&["volume", "inspect", "--format", "{{json .}}", name]).await?;
	let volume: Value = serde_json::from_str(&info)?;
	if volume["Name"] != name
		|| volume["Labels"]["com.docker.compose.project"] != project
		|| volume["Labels"]["com.docker.compose.volume"] != mount.key
		|| volume["Driver"] != "local"
		|| !volume["Options"].is_null() && volume["Options"] != json!({})
	{
		return Err(format!("refusing storage outside the selected Compose project: {name}").into());
	}
	Ok(volume["CreatedAt"]
		.as_str()
		.ok_or("volume has no creation time")?
		.to_owned())
}
impl Selection {
	// A live directory proves ownership of its own mount only. A detached
	// base volume needs a matching receipt from this deployment.
	fn attached(&self, root: &Path) -> Result<BTreeSet<&str>> {
		let mut attached = BTreeSet::new();
		let projects: BTreeMap<_, _> = self.projects.iter().map(|p| (&p.key, p)).collect();
		for (id, container) in &self.containers {
			if id.len() != 64 || !id.bytes().all(|b| b.is_ascii_hexdigit()) {
				return Err("invalid container identity".into());
			}
			let project = projects.get(&container.owner).ok_or("unknown deployment member")?;
			if container.project != project.project || !project.volumes.iter().any(|v| v.service == container.service) {
				return Err("unexpected Compose project or service".into());
			}
			let expected = if project.key == "@base" {
				attached.insert(container.service.as_str());
				root.to_owned()
			} else {
				root.join("bots").join(&project.key)
			};
			if container.directory.canonicalize()? != expected.canonicalize()? {
				return Err("container belongs to another deployment directory".into());
			}
		}
		Ok(attached)
	}
	async fn check(&self, root: &Path, prior: &BTreeMap<String, String>) -> Result<BTreeMap<String, String>> {
		let attached = self.attached(root)?;
		let mut seen = BTreeSet::new();
		let mut volumes = BTreeMap::new();
		let existing = docker(&["volume", "ls", "--quiet"]).await?;
		let names: BTreeSet<_> = existing.lines().collect();

		for project in &self.projects {
			for mount in &project.volumes {
				let name = &mount.name;
				if !seen.insert(name) {
					return Err("two resources share a volume".into());
				}
				if names.contains(name.as_str()) {
					let created = inspect_volume(mount, &project.project).await?;
					if project.key == "@base"
						&& !attached.contains(mount.service.as_str())
						&& prior.get(name) != Some(&created)
					{
						return Err(format!(
							"start the {} service before resetting detached volume {name}",
							mount.service
						)
						.into());
					}
					volumes.insert(name.clone(), created);
					let ids = docker(&["ps", "-aq", "--no-trunc", "--filter", &format!("volume={name}")]).await?;
					if ids.lines().any(|id| !self.containers.contains_key(id)) {
						return Err("another container uses a selected volume".into());
					}
				}
			}
		}
		Ok(volumes)
	}
}
impl Inventory {
	pub async fn read(root: &Path, cfg: &Baseline, inputs: &inputs::Inputs) -> Result<Self> {
		let path = root.join("lock");
		if path.is_symlink() {
			return Err("linked deployment lock".into());
		}
		let lease = fs::OpenOptions::new()
			.read(true)
			.write(true)
			.create(true)
			.truncate(false)
			.open(path)?;
		lease.try_lock().map_err(|_| "another deployment operation is active")?;
		let selected = fs::read_to_string(root.join("image"))?;
		let image = docker(&["image", "inspect", "--format", "{{.Id}}", selected.trim()]).await?;
		if !image
			.strip_prefix("sha256:")
			.is_some_and(|id| id.len() == 64 && id.bytes().all(|c| c.is_ascii_hexdigit()))
		{
			return Err("cannot verify selected image".into());
		}
		let selection: Selection = serde_json::from_slice(&host::cli(root, &["inventory"], &[]).await?)?;
		let mut recovery: Receipt = storage::read(&pending(root), 1024 * 1024)?
			.map(|b| serde_json::from_slice(&b))
			.transpose()?
			.unwrap_or_default();
		recovery.plan(root, cfg, &selection.projects)?;
		for member in cfg.bots.values().filter_map(intent::Member::running) {
			member.check_source(root)?;
		}
		recovery.volumes = selection.check(root, &recovery.volumes).await?;
		let receipts = receipts(root)?;
		let digest = rooms_application::fields::lower_hex(&Sha256::digest(serde_json::to_vec(&(
			"rooms-reset-v1",
			storage::read(&root.join("console/reset-id"), 64)?,
			root,
			&inputs.version,
			&image,
			&selection,
			&recovery,
			&receipts,
		))?));
		Ok(Self {
			lease,
			selection,
			recovery,
			receipts,
			image,
			digest,
		})
	}
	pub fn preview(&self, cfg: &Baseline) -> Result<Value> {
		let remove = self
			.selection
			.projects
			.iter()
			.filter(|p| p.key != "@base")
			.map(|p| p.key.as_str())
			.collect::<Vec<_>>();
		let start = cfg
			.bots
			.iter()
			.filter_map(|(key, m)| m.running().map(|spec| spec.nickname(key)))
			.collect::<Vec<_>>();
		let homes = self.recovery.homes.keys().map(String::as_str).collect::<Vec<_>>();
		let names = self.recovery.volumes.keys().map(String::as_str).collect::<Vec<_>>();
		let rooms = cfg.rooms.iter().map(|r| r.name.as_str()).collect::<Vec<_>>();
		let list = |names: &[&str]| {
			if names.is_empty() {
				"none".to_owned()
			} else {
				names.join(", ")
			}
		};
		let summary = format!(
			concat!(
				"Reset preview\n",
				"Replacing the directory and shared session erases Rooms identities, grants, messages and history.\n",
				"Remove members: {}\nRemove volumes: {}\nRemove room recovery records: {}\n",
				"Rebuild as {}. Rooms: {}. Bots: {}.\nReuse agent homes for these bot keys: {}\n",
				"Confirm with --reset --confirm {}"
			),
			list(&remove),
			list(&names),
			self.receipts.len(),
			cfg.owner,
			list(&rooms),
			list(&start),
			list(&homes),
			self.digest
		);
		Ok(json!({
			"ok": true, "summary": summary, "confirm": self.digest,
			"removeMembers": remove, "volumes": names, "roomReceipts": self.receipts.len(),
			"reuseAgentHomes": homes, "target": cfg, "generation": cfg.generation()?
		}))
	}
	pub async fn replace(self, root: &Path, confirm: &str) -> Result<()> {
		if confirm != self.digest {
			return Err("reset preview changed. Run --reset again and review the new inventory".into());
		}
		// The receipt records ownership evidence, never permission to continue.
		// A new invocation always requires a new preview of what remains.
		host::write(&pending(root), &serde_json::to_vec(&self.recovery)?)?;
		host::write(&root.join("console/reset-id"), operation()?.as_bytes())?;
		let ids = &self.selection.containers;
		if !ids.is_empty() {
			let mut args = vec!["stop", "--time", "30"];
			args.extend(ids.keys().map(String::as_str));
			docker(&args)
				.await
				.map_err(|_| "reset could not stop every container. Inspect the deployment and preview again")?;
			let mut args = vec!["rm"];
			args.extend(ids.keys().map(String::as_str));
			docker(&args)
				.await
				.map_err(|_| "reset stopped during container removal. Inspect the deployment before restarting")?;
		}
		for p in self.selection.projects.iter().rev() {
			for mount in &p.volumes {
				let name = &mount.name;
				let Some(created) = self.recovery.volumes.get(name) else {
					continue;
				};
				if &inspect_volume(mount, &p.project).await? != created {
					return Err("volume replaced during reset".into());
				}
				docker(&["volume", "rm", name]).await.map_err(|_| {
					format!("reset stopped at {name}. Containers are down. Earlier removals may have completed")
				})?;
			}
		}
		for path in self.receipts {
			fs::remove_file(path)?
		}
		self.recovery.archive(root)?;
		fs::remove_file(pending(root))?;
		fs::File::open(root.join("console"))?.sync_all()?;
		drop(self.lease);
		host::cli(root, &["up"], &["--image", &self.image])
			.await
			.map_err(|_| "reset removed Rooms data. Restore the base with deployment up, then run configure --apply")?;
		Ok(())
	}
}
#[cfg(test)]
mod tests {
	use super::*;
	#[test]
	fn a_directory_container_cannot_vouch_for_the_session_volume() -> Result<()> {
		let root = std::env::temp_dir();
		let mut selection: Selection = serde_json::from_value(json!({
			"projects":[{"key":"@base","project":"rooms","volumes":[
				{"service":"directory","key":"directory-state","name":"a"},
				{"service":"session","key":"session-state","name":"b"}
			]}],
			"containers":{("a".repeat(64)):{"owner":"@base","service":"directory","project":"rooms","directory":root}}
		}))?;
		assert_eq!(selection.attached(&root)?, BTreeSet::from(["directory"]));
		selection.containers.values_mut().next().unwrap().project = "other".into();
		assert!(selection.attached(&root).is_err());
		Ok(())
	}
	#[test]
	fn reset_detaches_unconfigured_members_and_only_reuses_signins_for_declared_members() -> Result<()> {
		let root = std::env::temp_dir().join(operation()?);
		let cfg: Baseline = serde_json::from_value(
			json!({"owner":"pat","bots":{"desk":{"state":"running","nickname":"scout","harness":"claude","permission":"safe"},"off":{"state":"stopped"}}}),
		)?;
		cfg.validate()?;
		for key in ["desk", "extra", "off"] {
			let path = root.join("bots").join(key);
			fs::create_dir_all(path.join("agent-home"))?;
			fs::write(path.join("agent-home/sign-in"), key)?;
			for name in ["bot-link", "project-id", "bot.env", "admin-access"] {
				fs::write(path.join(name), key)?;
			}
			let project = Project {
				key: key.into(),
				project: format!("project-{key}"),
				volumes: vec![],
			};
			let mut record = Receipt::default();
			record.plan(&root, &cfg, std::slice::from_ref(&project))?;
			let receipt = serde_json::to_vec(&record)?;
			let kept = root.join("retained").join(project.project);
			fs::create_dir_all(root.join("retained"))?;
			fs::rename(&path, &kept)?;
			let mut resumed: Receipt = serde_json::from_slice(&receipt)?;
			if key == "desk" {
				fs::rename(kept.join("agent-home"), kept.join("original"))?;
				fs::create_dir(kept.join("agent-home"))?;
				assert!(resumed.plan(&root, &cfg, &[]).is_err());
				assert!(resumed.archive(&root).is_err());
				assert!(!path.exists());
				fs::remove_dir(kept.join("agent-home"))?;
				fs::rename(kept.join("original"), kept.join("agent-home"))?;
			}
			resumed.plan(&root, &cfg, &[])?;
			resumed.archive(&root)?;
			resumed.archive(&root)?;
			assert_eq!(path.join("agent-home/sign-in").exists(), key == "desk");
			let signed_in = if key == "desk" { &path } else { &kept };
			assert_eq!(fs::read_to_string(signed_in.join("agent-home/sign-in"))?, key);
			assert!(kept.join("bot.env").is_file());
			for name in ["bot-link", "project-id", "admin-access"] {
				assert!(!kept.join(name).exists());
				assert!(!path.join(name).exists());
			}
		}
		fs::remove_dir_all(root)?;
		Ok(())
	}
	#[test]
	fn a_home_provisioned_before_first_start_belongs_in_the_preview() -> Result<()> {
		let root = std::env::temp_dir().join(operation()?);
		let home = root.join("bots/desk/agent-home");
		fs::create_dir_all(&home)?;
		let cfg: Baseline = serde_json::from_value(
			json!({"owner":"pat","bots":{"desk":{"state":"running","harness":"pi","permission":"full"}}}),
		)?;
		let mut record = Receipt::default();
		record.plan(&root, &cfg, &[])?;
		assert!(record.homes.contains_key("desk"));
		record.archive(&root)?;
		fs::rename(&home, root.join("original"))?;
		fs::create_dir(&home)?;
		assert!(record.plan(&root, &cfg, &[]).is_err());
		assert!(record.archive(&root).is_err());
		fs::remove_dir_all(root)?;
		Ok(())
	}
	#[test]
	fn recovery_records_must_be_files_owned_by_the_deployment() -> Result<()> {
		use std::os::unix::fs::symlink;
		let root = std::env::temp_dir().join(operation()?);
		let dir = root.join("baseline-rooms");
		fs::create_dir_all(&dir)?;
		fs::write(dir.join("6162"), "private")?;
		assert_eq!(receipts(&root)?, [dir.join("6162")]);
		symlink("6162", dir.join("6163"))?;
		assert!(receipts(&root).is_err());
		fs::remove_dir_all(root)?;
		Ok(())
	}
}
