//! A target can be replaced many times before apply. Remember the project
//! we created or adopted independently of the last target and of live names.
use super::{Baseline, Result, Writer, baseline, reset, write};
use crate::deployment::provider::Workloads;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{collections::BTreeMap, path::Path, sync::Arc};

const FILE: &str = "managed.json";
const LIMIT: usize = 128 * 1024;

#[derive(Default, Serialize)]
pub(in crate::deployment) struct Managed(BTreeMap<String, String>);

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Inventory<T> {
	bots: Vec<T>,
}

impl Managed {
	pub fn read(root: &Path) -> Result<Self> {
		let path = root.join(FILE);
		if path.is_symlink() {
			return Err("Expected a private management inventory.".into());
		}
		let Some(bytes) = rooms_platform::storage::read(&path, LIMIT)? else {
			return Ok(Self::default());
		};
		let saved: Inventory<(String, String)> = serde_json::from_slice(&bytes)?;
		let mut result = Self::default();
		for (name, project) in saved.bots {
			if !baseline::valid_key(&name)
				|| name == "bot-admin"
				|| project.is_empty()
				|| project.chars().any(char::is_control)
				|| result.0.insert(name, project).is_some()
			{
				return Err("Invalid managed bot inventory. The host administrator must restore managed.json.".into());
			}
		}
		Ok(result)
	}

	pub(super) fn save<Lease>(&self, writer: &Writer<'_, Lease>) -> Result<()> {
		let bytes = serde_json::to_vec(&Inventory {
			bots: self.0.iter().collect(),
		})?;
		if bytes.len() > LIMIT {
			return Err("Management inventory is full. Finish pending removals first.".into());
		}
		write(&writer.root.join(FILE), &bytes)
	}

	pub fn owns(&self, name: &str) -> bool {
		self.0.contains_key(name)
	}

	pub fn verify(&self, name: &str, project: &str) -> Result<()> {
		if self.0.get(name).is_some_and(|expected| expected != project) {
			return Err(
				format!("Bot {name} belongs to a different project. Review --unmanage {name} on the host.").into(),
			);
		}
		Ok(())
	}

	// Both the full plan and the single-bot recovery commands use this selection.
	pub fn retirements(&self, cfg: &Baseline, scope: &baseline::Scope) -> Vec<Arc<str>> {
		if !matches!(scope, baseline::Scope::All) {
			return vec![];
		}
		let mut names: Vec<Arc<str>> = self
			.0
			.keys()
			.filter(|name| !cfg.bots.contains_key(*name))
			.chain(
				cfg.bots
					.iter()
					.filter_map(|(name, member)| matches!(member, baseline::Member::Removed {}).then_some(name)),
			)
			.map(|name| name.as_str().into())
			.collect();
		names.sort_unstable();
		names
	}

	pub fn created(writer: &Writer<'_>, name: &str, project: String) -> Result<()> {
		if name == "bot-admin" {
			return Ok(());
		}
		let mut managed = Self::read(writer.root)?;
		managed.0.insert(name.into(), project);
		managed.save(writer)
	}

	pub fn forget(&mut self, writer: &Writer<'_>, names: &[Arc<str>]) -> Result<()> {
		if !names.iter().any(|name| self.owns(name)) {
			return Ok(());
		}
		for name in names {
			self.0.remove(name.as_ref());
		}
		self.save(writer)
	}

	pub fn change(
		provider: &impl Workloads,
		root: &Path,
		maintenance: Option<&Path>,
		name: &str,
		adopt: bool,
		confirm: Option<&str>,
	) -> Result<Value> {
		let _locks = super::lock(root, maintenance)?;
		let writer = Writer::local(root)?;
		if reset::Progress::read(root)? != reset::Progress::Idle {
			return Err("Finish the reset before changing management.".into());
		}
		let cfg = Baseline::saved(root)?.ok_or("Register a target first.")?;
		cfg.validate()?;
		let mut managed = Self::read(root)?;
		if !baseline::valid_key(name) || name == "bot-admin" {
			return Err("Expected a bot key other than bot-admin.".into());
		}
		if matches!(cfg.bots.get(name), Some(baseline::Member::Removed {})) {
			return Err("Remove the explicit deletion request before changing management.".into());
		}
		let (action, project, effect) = if adopt {
			if !cfg.bots.contains_key(name) {
				return Err("Declare the bot as running or stopped before adopting it.".into());
			}
			let id = provider
				.project(root, name)?
				.ok_or("No existing bot project to adopt.")?;
			managed.verify(name, &id)?;
			("adopt", id, "Omitting this bot will plan permanent removal.")
		} else {
			let Some(id) = managed.0.get(name) else {
				return Ok(
					json!({"ok":true,"bot":name,"managed":false,"summary":format!("{name} is already unmanaged.")}),
				);
			};
			(
				"unmanage",
				id.clone(),
				"Omitting this bot will leave it in place. Any current settings still apply.",
			)
		};
		if adopt && managed.owns(name) {
			return Ok(json!({"ok":true,"bot":name,"managed":true,"summary":format!("{name} is already managed.")}));
		}
		let digest = rooms_application::fields::lower_hex(&Sha256::digest(serde_json::to_vec(&(
			"rooms.management.v1",
			root.as_os_str().as_encoded_bytes(),
			cfg.generation()?,
			action,
			name,
			&project,
		))?));
		let Some(confirm) = confirm else {
			return Ok(
				json!({"ok":true,"action":action,"bot":name,"project":project,"confirm":digest,
                "summary":format!("{name} ({project}). {effect} Confirm with configure --{action} {name} --confirm {digest}")}),
			);
		};
		if confirm != digest {
			return Err("Management preview changed. Review the bot again.".into());
		}
		if adopt {
			managed.0.insert(name.into(), project);
		} else {
			managed.0.remove(name);
		}
		managed.save(&writer)?;
		Ok(json!({"ok":true,"bot":name,"managed":adopt,"summary":format!("Updated management for {name}. {effect}")}))
	}
}

#[cfg(test)]
mod tests {
	use super::*;
	use crate::deployment::{Infrastructure, baseline::Scope};
	use rooms_testing::scratch::Scratch;
	use std::fs;

	#[test]
	fn adoption_and_handoff_bind_the_target_and_project_without_changing_either() -> Result<()> {
		let root = Scratch::create("bot-management");
		let cfg: Baseline = serde_json::from_value(json!({"owner":"pat","bots":{"desk":{"state":"stopped"}}}))?;
		cfg.save(&root)?;
		let project = root.join("bots/desk/project-id");
		fs::create_dir_all(project.parent().unwrap())?;
		fs::write(&project, "a".repeat(32))?;
		let provider = Infrastructure::default();
		let request = |adopt, confirm: Option<&str>| Managed::change(&provider, &root, None, "desk", adopt, confirm);
		let preview = request(true, None)?;
		let confirm = preview["confirm"].as_str();
		assert!(confirm.is_some());
		assert!(!Managed::read(&root)?.owns("desk"));
		fs::write(&project, "b".repeat(32))?;
		assert!(request(true, confirm).is_err());
		fs::write(&project, "a".repeat(32))?;
		assert_eq!(request(true, confirm)?["managed"], true);
		let managed = Managed::read(&root)?;
		assert!(managed.retirements(&cfg, &Scope::All).is_empty());
		assert!(managed.verify("desk", "different").is_err());
		let handoff = request(false, None)?;
		let empty: Baseline = serde_json::from_value(json!({"owner":"pat"}))?;
		empty.save(&root)?;
		assert!(request(false, handoff["confirm"].as_str()).is_err());
		assert!(managed.retirements(&empty, &Scope::Bots).is_empty());
		assert_eq!(managed.retirements(&empty, &Scope::All), vec![Arc::<str>::from("desk")]);
		let handoff = request(false, None)?;
		assert_eq!(request(false, handoff["confirm"].as_str())?["managed"], false);
		assert!(Managed::read(&root)?.retirements(&empty, &Scope::All).is_empty());
		assert_eq!(fs::read_to_string(project)?, "a".repeat(32));
		assert_eq!(Baseline::saved(&root)?.unwrap().generation()?, empty.generation()?);
		Ok(())
	}

	#[test]
	fn invalid_inventory_cannot_supply_keys_or_silently_drop_ownership() -> Result<()> {
		let root = Scratch::create("bad-management");
		for bots in [
			json!([["../desk", "abc"]]),
			json!([["bot-admin", "abc"]]),
			json!([["desk", "a"], ["desk", "b"]]),
		] {
			fs::write(root.join(FILE), serde_json::to_vec(&json!({"bots":bots}))?)?;
			assert!(Managed::read(&root).is_err());
		}
		Ok(())
	}
}
