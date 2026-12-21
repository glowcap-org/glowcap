//! A registration replaces desired state under the controller's deployment
//! lock. It never changes a live resource. Repeating an accepted submission
//! after losing the reply is safe.
use super::*;
use rooms_platform::storage;
use sha2::{Digest, Sha256};
const MAX_TARGET: usize = 1024 * 1024;

#[derive(serde::Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Registration {
	expected: String,
	target: Baseline,
}
impl Registration {
	pub(crate) fn read(path: &Path, expected: &str) -> Result<Self> {
		let bytes = storage::read(path, MAX_TARGET)?.ok_or("missing registration file")?;
		Ok(Self {
			expected: expected.to_owned(),
			target: serde_json::from_slice(&bytes)?,
		})
	}
	pub(super) fn commit(&self, root: &Path) -> Result<Value> {
		let path = root.join("baseline.json");
		let graph = self.target.register(None)?;
		let generation = self.target.generation()?;
		let current = match storage::read(&path, MAX_TARGET)? {
			Some(bytes) => serde_json::from_slice::<Baseline>(&bytes)?.generation()?,
			None => "absent".to_owned(),
		};
		if current != generation {
			if current != self.expected {
				return Err(
					format!("Saved target changed. Review generation {current} before registering again.").into(),
				);
			}
			self.target.save(root)?;
		}
		Ok(
			json!({"ok":true,"generation":generation,"resources":graph.layers.iter().map(Vec::len).sum::<usize>(),"summary":format!("Registered {generation}. Review the plan before applying it.")}),
		)
	}
}
impl Baseline {
	pub(super) fn generation(&self) -> Result<String> {
		Ok(rooms_application::fields::lower_hex(&Sha256::digest(
			serde_json::to_vec(self)?,
		)))
	}
	pub(super) fn save(&self, root: &Path) -> Result<()> {
		let mut bytes = serde_json::to_vec_pretty(self)?;
		bytes.push(b'\n');
		if bytes.len() > MAX_TARGET {
			return Err("registered baseline exceeds 1 MiB".into());
		}
		host::write(&root.join("baseline.json"), &bytes)
	}
}

#[cfg(test)]
mod tests {
	use super::*;
	#[test]
	fn stale_or_invalid_submissions_leave_the_saved_generation_intact() -> Result<()> {
		let root = std::env::temp_dir().join(operation()?);
		std::fs::create_dir(&root)?;
		let mut submission = Registration {
			expected: "absent".into(),
			target: serde_json::from_value(json!({"owner":"pat"}))?,
		};
		let first = submission.commit(&root)?;
		assert_eq!(submission.commit(&root)?, first);
		submission.target.owner = "lee".into();
		assert!(submission.commit(&root).is_err());
		submission.expected = first["generation"].as_str().unwrap().into();
		submission.target.bots.insert("lee".into(), intent::Member::Stopped {});
		assert!(submission.commit(&root).is_err());
		assert_eq!(intent::load(&root)?.owner, "pat");
		submission.target.bots.clear();
		assert_ne!(submission.commit(&root)?, first);
		assert_eq!(intent::load(&root)?.owner, "lee");
		std::fs::remove_dir_all(&root)?;
		Ok(())
	}
}
