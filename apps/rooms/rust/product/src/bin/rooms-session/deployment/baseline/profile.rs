//! Portable bot settings and the checks a running agent must pass.
use super::*;
use rooms_product::bot_settings::Permission;
use serde_json::Value;

#[derive(Deserialize, serde::Serialize, Clone, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Bot {
	#[serde(default, skip_serializing_if = "Option::is_none")]
	pub(in crate::deployment) nickname: Option<String>,
	pub(in crate::deployment) harness: String,
	pub(in crate::deployment) permission: Permission,
	pub project: Option<String>,
	#[serde(default, skip_serializing_if = "Option::is_none")]
	pub(in crate::deployment) model: Option<String>,
	#[serde(default, skip_serializing_if = "Option::is_none")]
	pub(in crate::deployment) effort: Option<String>,
	#[serde(default, deserialize_with = "ordered")]
	pub operators: Vec<String>,
}

impl Bot {
	pub fn preflight(&self, report: &Value) -> Result<()> {
		for source in ["agent", "status"] {
			let permission = report[source]["permission"]
				.as_str()
				.and_then(Permission::parse)
				.ok_or("cannot verify bot permission before restart")?;
			if self.permission.requires_flag(permission) {
				return Err("Only the host can raise a safe bot to full. Start it once with --permission=full before applying this target".into());
			}
		}
		Ok(())
	}
	pub fn verify(&self, report: &Value, workdir: &str) -> Result<()> {
		self.preflight(report)?;
		let saved = &report["agent"];
		let setting = |value: &Value, expected: &Option<String>| match expected {
			Some(id) => value == id,
			None => value.is_null(),
		};
		let matches = |source: &Value| {
			source["harness"] == self.harness
				&& source["permission"] == self.permission.as_str()
				&& setting(&source["model"], &self.model)
				&& setting(&source["effort"], &self.effort)
		};
		if !matches(saved)
			|| !matches(&report["status"])
			|| saved["session_scope"] != "bot"
			|| saved["extensions"] != "none"
			|| saved["watch_detail"] != "outline"
			|| saved["workdir"] != workdir
		{
			return Err("Bot settings differ from the target. The host administrator can check deployment overrides and restart the bot with the saved settings".into());
		}
		Ok(())
	}
	pub fn nickname<'a>(&'a self, key: &'a str) -> &'a str {
		self.nickname.as_deref().unwrap_or(key)
	}
	pub fn validate(&self) -> Result<()> {
		match (self.harness.as_str(), self.permission.as_str()) {
			("claude", "safe") => {}
			(value, "full") if known_harness(value) => {}
			_ => return Err("choose safe or full for Claude and full for Codex or Pi".into()),
		}
		// Identifiers are data, even when supplied through an environment file.
		for id in [&self.model, &self.effort].into_iter().flatten() {
			if id.is_empty()
				|| id.len() > 256
				|| !id
					.bytes()
					.all(|c| c.is_ascii_alphanumeric() || b"-_./:+[]@".contains(&c))
			{
				return Err("use an agent model or effort identifier without whitespace or shell syntax".into());
			}
		}
		if let Some(name) = &self.project {
			validate_project(name)?;
		}
		Ok(())
	}
}

pub(super) fn known_harness(value: &str) -> bool {
	matches!(value, "claude" | "codex" | "pi")
}

pub(super) fn validate_project(name: &str) -> Result<()> {
	if name.is_empty()
		|| name.len() > 64
		|| !name.as_bytes()[0].is_ascii_alphanumeric()
		|| !name
			.bytes()
			.all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
	{
		return Err("use a local project name, not a path".into());
	}
	Ok(())
}
