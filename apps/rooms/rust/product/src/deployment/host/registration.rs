//! A registration replaces desired state under the controller's deployment
//! lock. It never changes a live resource. Repeating an accepted submission
//! after losing the reply is safe.
use super::{Baseline, Result};
#[cfg(test)]
use crate::deployment::operation;
use rooms_platform::storage;
use serde::Deserialize;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::path::Path;
const TARGET: &str = "baseline.json";
const MAX_TARGET: usize = 1024 * 1024;

#[derive(serde::Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Registration {
	expected: String,
	target: Baseline,
}
impl Registration {
	pub(crate) fn read(path: &Path, expected: &str) -> Result<Self> {
		Ok(Self {
			expected: expected.to_owned(),
			target: Baseline::read(path)?.ok_or("missing registration file")?,
		})
	}
	pub fn commit(&self, root: &Path) -> Result<Value> {
		self.target.validate()?;
		let generation = self.target.generation()?;
		let current = match Baseline::saved(root)? {
			Some(target) => target.generation()?,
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
			json!({"ok":true,"generation":generation,"summary":format!("Registered {generation}. Review the plan before applying it.")}),
		)
	}
}
impl Baseline {
	fn read(path: &Path) -> Result<Option<Self>> {
		Ok(storage::read(path, MAX_TARGET)?
			.as_deref()
			.map(serde_json::from_slice)
			.transpose()?)
	}
	pub fn saved(root: &Path) -> Result<Option<Self>> {
		Self::read(&root.join(TARGET))
	}
	pub fn generation(&self) -> Result<String> {
		Ok(rooms_application::fields::lower_hex(&Sha256::digest(
			serde_json::to_vec(self)?,
		)))
	}
	pub fn save(&self, root: &Path) -> Result<()> {
		let mut bytes = serde_json::to_vec_pretty(self)?;
		bytes.push(b'\n');
		if bytes.len() > MAX_TARGET {
			return Err("registered baseline exceeds 1 MiB".into());
		}
		super::write(&root.join(TARGET), &bytes)
	}
}

#[cfg(test)]
mod tests {
	use super::*;
	use crate::deployment::baseline::Member;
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
		submission.target.bots.insert("lee".into(), Member::Stopped {});
		assert!(submission.commit(&root).is_err());
		assert_eq!(Baseline::saved(&root)?.unwrap().owner, "pat");
		submission.target.bots.clear();
		assert_ne!(submission.commit(&root)?, first);
		assert_eq!(Baseline::saved(&root)?.unwrap().owner, "lee");
		std::fs::remove_dir_all(&root)?;
		Ok(())
	}
}
