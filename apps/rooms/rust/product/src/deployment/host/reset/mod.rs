//! Host-only rebuild. The preview and confirmation both take the Compose
//! writer lease. No global prune, prefix matching or recursive host deletion.
mod archive;
use super as host;
use super::*;
use rooms_platform::storage;
use serde::Deserialize;
use sha2::{Digest, Sha256};
use std::{
	collections::{BTreeMap, BTreeSet},
	fs,
};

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
	configuration: [u8; 32],
	projects: Vec<Project>,
	containers: BTreeMap<String, Container>,
}
#[derive(Default, Deserialize, serde::Serialize)]
struct Receipt {
	volumes: BTreeMap<String, String>,
	members: BTreeMap<String, archive::Member>,
	homes: BTreeMap<String, archive::Identity>,
}
pub struct Inventory<'a> {
	writer: &'a host::Writer<'a>,
	selection: Selection,
	inputs: inputs::Inputs,
	recovery: Receipt,
	receipts: RoomRecords,
	image: String,
	digest: String,
}
pub fn pending(root: &Path) -> PathBuf {
	root.join("console/reset-pending.json")
}
pub fn rebuilding(root: &Path) -> PathBuf {
	root.join("console/reset-rebuild.json")
}
pub const INTERRUPTED: &str = "Reset is incomplete. Some data may already be gone. If the reset stopped, run configure --reset, review what remains and confirm the new preview.";
pub const REBUILD: &str = "Rooms data was reset. If the base is down, run deployment up. Finish with configure --apply. Do not repeat the reset.";
/// The on-disk transition is authoritative even if teardown failed between
/// the rename and the directory sync, or the host never received its reply.
#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Progress {
	Idle,
	Interrupted,
	Rebuilding,
}
impl Progress {
	pub fn read(root: &Path) -> Result<Self> {
		Ok(if pending(root).try_exists()? {
			Self::Interrupted
		} else if rebuilding(root).try_exists()? {
			Self::Rebuilding
		} else {
			Self::Idle
		})
	}
	pub fn describe(self, report: &mut Value) {
		match self {
			Self::Idle => return,
			Self::Interrupted => report["summary"] = json!(INTERRUPTED),
			Self::Rebuilding => {
				report["summary"] = json!(REBUILD);
				report["reset"] = json!(true);
				report["rebuilding"] = json!(true);
			}
		}
		report["converged"] = json!(false);
	}
}
pub fn finish_rebuild(root: &Path) -> Result<()> {
	// Retire the old projection before clearing the durable marker.
	// A one-shot controller has no watch cycle to replace it.
	host::retire_view(root)?;
	fs::remove_file(rebuilding(root))?;
	fs::File::open(root.join("console"))?.sync_all()?;
	Ok(())
}
// Bind deletion to the files in the preview without reading their recovery keys.
#[derive(PartialEq, Eq, serde::Serialize)]
struct Record {
	device: u64,
	inode: u64,
	changed: (i64, i64),
}
type RoomRecords = BTreeMap<PathBuf, Record>;

fn receipts(root: &Path) -> Result<RoomRecords> {
	use std::os::unix::fs::MetadataExt;

	let dir = root.join("baseline-rooms");
	directory(&dir)?;
	let mut records = RoomRecords::new();
	if dir.try_exists()? {
		for entry in fs::read_dir(dir)? {
			let entry = entry?;
			let meta = entry.metadata()?;
			if !meta.is_file() || !entry.file_name().as_encoded_bytes().iter().all(u8::is_ascii_hexdigit) {
				return Err("inspect unexpected entries under baseline-rooms before reset".into());
			}
			records.insert(
				entry.path(),
				Record {
					device: meta.dev(),
					inode: meta.ino(),
					changed: (meta.ctime(), meta.ctime_nsec()),
				},
			);
		}
	}
	Ok(records)
}
fn remove_receipts(root: &Path, approved: RoomRecords) -> Result<()> {
	if receipts(root)? != approved {
		return Err("room recovery records changed during reset".into());
	}
	for path in approved.into_keys() {
		fs::remove_file(path)?;
	}
	// An earlier attempt may have removed the last file without syncing.
	let dir = root.join("baseline-rooms");
	if dir.try_exists()? {
		fs::File::open(dir)?.sync_all()?;
	}
	Ok(())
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
	// A reset archives a selected active project. Anything else left behind
	// would prevent verification while explicit removal is locked out.
	fn check_removals(&self, rows: host::Removals) -> Result<()> {
		for (name, row) in rows {
			if let Some(remaining) = row
				&& !(remaining.active && self.projects.iter().any(|p| p.key == name))
			{
				return Err(format!(
					"Cannot reset while {name} has unselected resources. {}. Inspect the member on the host first.",
					remaining.reason
				)
				.into());
			}
		}
		Ok(())
	}

	fn validate_containers(&self, root: &Path) -> Result<()> {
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
				root.to_owned()
			} else {
				root.join("bots").join(&project.key)
			};
			if container.directory.canonicalize()? != expected.canonicalize()? {
				return Err("container belongs to another deployment directory".into());
			}
		}
		Ok(())
	}
	/// Compose labels establish which project owns a container. Only the
	/// actual users of this volume establish that it is attached to that
	/// service. A detached base volume needs a matching reset receipt.
	fn check_users(&self, project: &Project, mount: &Mount, users: &str, recorded: bool) -> Result<()> {
		for id in users.lines() {
			let container = self
				.containers
				.get(id)
				.ok_or("another container uses a selected volume")?;
			if container.owner != project.key || container.service != mount.service {
				return Err("a selected volume is mounted by the wrong deployment service".into());
			}
		}
		if project.key == "@base" && users.is_empty() && !recorded {
			return Err(Fault::Said(format!(
				"Start the {} service before resetting detached volume {}",
				mount.service, mount.name
			)));
		}
		Ok(())
	}
	async fn check(&self, root: &Path, prior: &BTreeMap<String, String>) -> Result<BTreeMap<String, String>> {
		self.validate_containers(root)?;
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
					let users = docker(&["ps", "-aq", "--no-trunc", "--filter", &format!("volume={name}")]).await?;
					self.check_users(project, mount, &users, prior.get(name) == Some(&created))?;
					volumes.insert(name.clone(), created);
				}
			}
		}
		Ok(volumes)
	}
}
impl<'a> Inventory<'a> {
	pub async fn read(writer: &'a host::Writer<'a>, cfg: &Baseline, removals: &[std::sync::Arc<str>]) -> Result<Self> {
		let root = writer.root;
		let selected = fs::read_to_string(root.join("image"))?;
		let image = docker(&["image", "inspect", "--format", "{{.Id}}", selected.trim()]).await?;
		if !image
			.strip_prefix("sha256:")
			.is_some_and(|id| id.len() == 64 && id.bytes().all(|c| c.is_ascii_hexdigit()))
		{
			return Err("cannot verify selected image".into());
		}
		let selection: Selection = serde_json::from_slice(&writer.cli(&["inventory"], &[]).await?)?;
		selection.check_removals(host::removals(root, removals).await?)?;
		let mut recovery: Receipt = storage::read(&pending(root), 1024 * 1024)?
			.map(|b| serde_json::from_slice(&b))
			.transpose()?
			.unwrap_or_default();
		recovery.plan(root, cfg, &selection.projects)?;
		let inputs = inputs::Inputs::for_reset(root, cfg).await?;
		recovery.volumes = selection.check(root, &recovery.volumes).await?;
		let receipts = receipts(root)?;
		let digest = rooms_application::fields::lower_hex(&Sha256::digest(serde_json::to_vec(&(
			"rooms-reset-v1",
			storage::read(&root.join("console/reset-id"), 64)?,
			root,
			cfg,
			inputs::implementation()?,
			&inputs,
			&image,
			&selection,
			&recovery,
			&receipts,
		))?));
		Ok(Self {
			writer,
			inputs,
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
	pub async fn rebuild(self, confirm: &str) -> Result<inputs::Inputs> {
		let root = self.writer.root;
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
		remove_receipts(root, self.receipts)?;
		self.recovery.archive(root)?;
		// Commit the transition in one rename. A crash before startup must
		// never leave the next host wondering whether to repeat deletion.
		fs::rename(pending(root), rebuilding(root))?;
		fs::File::open(root.join("console"))?.sync_all()?;
		self.writer.cli(&["up"], &["--image", &self.image]).await?;
		Ok(self.inputs)
	}
}
#[cfg(test)]
mod tests {
	use super::*;
	#[test]
	fn a_directory_container_cannot_vouch_for_the_session_volume() -> Result<()> {
		let root = std::env::temp_dir();
		let mut selection: Selection = serde_json::from_value(json!({
			"configuration":([0u8;32]),
			"projects":[{"key":"@base","project":"rooms","volumes":[
				{"service":"directory","key":"directory-state","name":"a"},
				{"service":"session","key":"session-state","name":"b"}
			]}],
			"containers":{("a".repeat(64)):{"owner":"@base","service":"directory","project":"rooms","directory":root}}
		}))?;
		selection.validate_containers(&root)?;
		let base = &selection.projects[0];
		let id = "a".repeat(64);
		let directory = &base.volumes[0];
		selection.check_users(base, directory, &id, false)?;
		assert!(selection.check_users(base, directory, "", false).is_err());
		selection.check_users(base, directory, "", true)?;
		assert!(selection.check_users(base, &base.volumes[1], &id, true).is_err());
		assert!(
			selection
				.check_users(base, directory, &format!("{id}\n{}", "b".repeat(64)), true)
				.is_err()
		);
		selection.containers.values_mut().next().unwrap().project = "other".into();
		assert!(selection.validate_containers(&root).is_err());
		Ok(())
	}
	#[test]
	fn reset_only_covers_an_active_removal_in_the_selected_projects() -> Result<()> {
		let mut selection = Selection {
			configuration: [0; 32],
			projects: vec![],
			containers: BTreeMap::new(),
		};
		let names = [std::sync::Arc::from("old")];
		let read = |data: &[u8]| host::decode_removals(&names, data);
		assert!(read(br#"{}"#).is_err());
		assert!(read(br#"{"other":null}"#).is_err());
		selection.check_removals(read(br#"{"old":null}"#)?)?;
		let active = br#"{"old":{"active":true,"reason":"present"}}"#;
		assert!(selection.check_removals(read(active)?).is_err());
		selection.projects.push(Project {
			key: "old".into(),
			project: "project-old".into(),
			volumes: vec![],
		});
		selection.check_removals(read(active)?)?;
		assert!(
			selection
				.check_removals(read(br#"{"old":{"active":false,"reason":"staged"}}"#)?)
				.is_err()
		);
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
				// A different project appeared after the archive rename.
				fs::create_dir(&path)?;
				fs::write(path.join("bot.env"), "unrelated")?;
				assert!(resumed.plan(&root, &cfg, &[]).is_err());
				assert!(resumed.archive(&root).is_err());
				assert!(!path.join("agent-home").exists());
				assert_eq!(fs::read_to_string(path.join("bot.env"))?, "unrelated");
				fs::remove_file(path.join("bot.env"))?;
				// An empty directory is expected after a crash just before
				// returning the home.
				resumed.plan(&root, &cfg, &[])?;
				fs::remove_dir(&path)?;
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
	fn resumed_reset_cannot_adopt_a_home_added_after_archiving() -> Result<()> {
		let root = std::env::temp_dir().join(operation()?);
		let cfg: Baseline = serde_json::from_value(
			json!({"owner":"pat","bots":{"desk":{"state":"running","harness":"pi","permission":"full"}}}),
		)?;
		let path = root.join("bots/desk");
		fs::create_dir_all(&path)?;
		let mut record = Receipt::default();
		record.plan(
			&root,
			&cfg,
			&[Project {
				key: "desk".into(),
				project: "original".into(),
				volumes: vec![],
			}],
		)?;
		record.archive(&root)?;
		fs::create_dir_all(path.join("agent-home"))?;
		assert!(record.plan(&root, &cfg, &[]).is_err());
		assert!(record.archive(&root).is_err());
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
		let path = root.join("bots/desk");
		let moved = root.join("moved");
		fs::rename(&path, &moved)?;
		std::os::unix::fs::symlink(&moved, &path)?;
		assert!(Receipt::default().plan(&root, &cfg, &[]).is_err());
		fs::remove_file(&path)?;
		fs::rename(&moved, &path)?;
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
		let preview = receipts(&root)?;
		assert_eq!(preview.len(), 1);
		fs::write(dir.join("6163"), "replacement")?;
		fs::rename(dir.join("6163"), dir.join("6162"))?;
		assert!(remove_receipts(&root, preview).is_err());
		assert_eq!(fs::read_to_string(dir.join("6162"))?, "replacement");
		remove_receipts(&root, receipts(&root)?)?;
		assert!(!dir.join("6162").exists());
		remove_receipts(&root, receipts(&root)?)?;
		fs::write(dir.join("6162"), "private")?;
		symlink("6162", dir.join("6163"))?;
		assert!(receipts(&root).is_err());
		fs::remove_dir_all(root)?;
		Ok(())
	}
}
