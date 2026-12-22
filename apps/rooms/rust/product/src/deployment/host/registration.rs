//! A registration replaces desired state under the controller's deployment
//! lock. It retires obsolete invitation sockets before saving the target.
//! Repeating an accepted submission after losing the reply is safe.
use super::{Baseline, Result, baseline::Member, reset};
use crate::deployment::Validated;
#[cfg(test)]
use crate::deployment::operation;
use rooms_platform::storage;
use serde::Deserialize;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::path::Path;
const TARGET: &str = "baseline.json";
pub(crate) const MAX_TARGET: usize = 1024 * 1024;

#[derive(serde::Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Registration {
	expected: String,
	target: Baseline,
}

/// Check exactly what registration can persist, before acquiring host authority.
pub(crate) fn validate_target(bytes: &[u8]) -> Result<Validated> {
	if bytes.len() > MAX_TARGET {
		return Err("Rooms target exceeds 1 MiB".into());
	}
	let target: Baseline = serde_json::from_slice(bytes)?;
	target.checked_contents()?;
	Ok(Validated {
		generation: target.generation()?,
		target,
	})
}

impl Registration {
	pub(crate) fn read(path: &Path, expected: &str) -> Result<Self> {
		Ok(Self {
			expected: expected.to_owned(),
			target: Baseline::read(path)?.ok_or("missing registration file")?,
		})
	}
	pub fn commit(&self, root: &Path) -> Result<Value> {
		// A mutation child may still own the previous controller's lease.
		// Registration never hands its lease to a subprocess.
		let _writer = storage::LocalLock::try_acquire(super::Writer::file(root)?).map_err(|_| super::Writer::BUSY)?;
		let contents = self.target.checked_contents()?;
		let generation = self.target.generation()?;
		// An older or damaged file must never be treated as absent. An
		// operator can still replace the exact bytes they inspected.
		let mut previous = None;
		let current = match storage::read(&root.join(TARGET), MAX_TARGET)? {
			Some(bytes) => match serde_json::from_slice::<Baseline>(&bytes) {
				Ok(target) if target.validate().is_ok() => {
					let generation = target.generation()?;
					previous = Some(target);
					generation
				}
				_ => format!("file:{}", rooms_application::fields::lower_hex(&Sha256::digest(&bytes))),
			},
			None => "absent".to_owned(),
		};
		if current != generation {
			if current != self.expected {
				return Err(
					format!("Saved target changed. Review generation {current} before registering again.").into(),
				);
			}
			// A repair to the target can unblock a rebuild. A new removal
			// cannot be confirmed until that same rebuild finishes.
			if reset::Progress::read(root)? != reset::Progress::Idle
				&& self.target.bots.iter().any(|(name, member)| {
					matches!(member, Member::Removed {})
						&& !matches!(
							previous.as_ref().and_then(|cfg| cfg.bots.get(name)),
							Some(Member::Removed {})
						)
				}) {
				return Err("Finish the reset before marking another bot for removal.".into());
			}
			super::admissions::prepare(root, &self.target)?;
			super::write(&root.join(TARGET), &contents)?;
		} else {
			// A rename can be visible after its directory sync failed.
			std::fs::File::open(root)?.sync_all()?;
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
		super::write(&root.join(TARGET), &self.checked_contents()?)
	}
	fn checked_contents(&self) -> Result<Vec<u8>> {
		self.validate()?;
		let mut bytes = serde_json::to_vec_pretty(self)?;
		bytes.push(b'\n');
		if bytes.len() > MAX_TARGET {
			return Err("registered baseline exceeds 1 MiB".into());
		}
		Ok(bytes)
	}
}

#[cfg(test)]
mod tests {
	use super::*;
	#[test]
	fn target_identity_tracks_assignments_independently_of_array_order() -> Result<()> {
		let mut input = json!({
			"owner":"pat",
			"operations":[{"session":"desk","capability":"diagnostics"},{"session":"@shared","capability":"operator"}],
			"bots":{
				"desk":{"state":"running","harness":"claude","permission":"safe","operators":["writer","@shared"]},
				"writer":{"state":"running","harness":"pi","permission":"full"}
			},
			"rooms":[{"name":"work","policy":"private","members":["writer","desk"],"admit":["writer","desk"]},
					 {"name":"general","policy":"open"}]
		});
		let check = |value: &Value| -> Result<String> { Ok(validate_target(&serde_json::to_vec(value)?)?.generation) };
		let original = check(&input)?;
		for path in [
			"/operations",
			"/bots/desk/operators",
			"/rooms/0/members",
			"/rooms/0/admit",
			"/rooms",
		] {
			let mut repeated = input.clone();
			let rows = repeated.pointer_mut(path).unwrap().as_array_mut().unwrap();
			rows.push(rows[0].clone());
			assert!(check(&repeated).is_err(), "{path}");
			input.pointer_mut(path).unwrap().as_array_mut().unwrap().reverse();
			assert_eq!(check(&input)?, original, "{path}");
		}
		input["bots"]["desk"]["permission"] = json!("full");
		assert_ne!(check(&input)?, original);
		Ok(())
	}
	#[test]
	fn validation_uses_the_same_room_names_as_the_directory() {
		let check = |name, policy| {
			validate_target(
				&serde_json::to_vec(&json!({
					"owner":"pat","rooms":[{"name":"Garden","policy":"open"},{"name":name,"policy":policy}]
				}))
				.unwrap(),
			)
		};
		assert!(check("garden", "open").is_err());
		assert!(check("garden", "private").is_ok());
		assert!(check("a\u{202e}b", "private").is_err());
	}

	#[test]
	fn registration_cannot_overtake_a_surviving_writer() -> Result<()> {
		let root = rooms_testing::scratch::Scratch::create("registration-lease");
		let request = Registration {
			expected: "absent".into(),
			target: serde_json::from_value(json!({"owner":"pat"}))?,
		};
		let writer = super::super::Writer::acquire(&root)?;
		let child = writer.lease.try_clone()?;
		drop(writer);
		assert!(request.commit(&root).is_err());
		assert!(!root.join(TARGET).exists());
		drop(child);
		Ok(())
	}
	#[test]
	fn unreadable_schema_requires_the_reviewed_file_digest() -> Result<()> {
		for previous in [br#"{"owner":"pat","operations":true}"#.as_slice(), br#"{"owner":""}"#] {
			let root = std::env::temp_dir().join(operation()?);
			std::fs::create_dir(&root)?;

			let path = root.join(TARGET);
			std::fs::write(&path, previous)?;
			let mut request = Registration {
				expected: "absent".into(),
				target: serde_json::from_value(json!({"owner":"pat"}))?,
			};
			assert!(request.commit(&root).is_err());
			request.expected = format!(
				"file:{}",
				rooms_application::fields::lower_hex(&Sha256::digest(previous))
			);
			std::fs::write(&path, b"changed")?;
			assert!(request.commit(&root).is_err());
			assert_eq!(std::fs::read(&path)?, b"changed");
			std::fs::write(&path, previous)?;
			let reply = request.commit(&root)?;
			assert_eq!(request.commit(&root)?, reply);
			std::fs::remove_dir_all(root)?;
		}
		Ok(())
	}
	#[test]
	fn a_rebuild_accepts_corrections_but_cannot_introduce_new_removals() -> Result<()> {
		let root = std::env::temp_dir().join(operation()?);
		std::fs::create_dir_all(root.join("console"))?;
		let mut request = Registration {
			expected: "absent".into(),
			target: serde_json::from_value(json!({"owner":"pat","bots":{"old":{"state":"removed"}}}))?,
		};
		request.expected = request.commit(&root)?["generation"].as_str().unwrap().into();
		std::fs::write(reset::rebuilding(&root), b"")?;
		request.target.bots.insert("new".into(), Member::Removed {});
		assert!(request.commit(&root).is_err());
		request.target.bots.remove("new");
		request.target.owner = "lee".into();
		request.commit(&root)?;
		std::fs::remove_dir_all(root)?;
		Ok(())
	}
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
