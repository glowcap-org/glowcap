//! A bot profile renders the same settings that the controller verifies
//! against the running agent. Host-only file contents stay out of reports.
use super::*;
use crate::bot_settings::Permission;
use serde_json::{Value, json};

#[derive(Deserialize, serde::Serialize, Clone, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Bot {
	#[serde(default, skip_serializing_if = "Option::is_none")]
	nickname: Option<String>,
	harness: String,
	permission: Permission,
	pub project: Option<String>,
	#[serde(default, skip_serializing_if = "Option::is_none")]
	model: Option<String>,
	#[serde(default, skip_serializing_if = "Option::is_none")]
	effort: Option<String>,
	#[serde(default)]
	pub operators: Vec<String>,
}

// A deployment may adopt a hand-configured member. Do not discard private
// settings or credentials when taking ownership of the generated file.
pub fn check_environment(bytes: &[u8]) -> Result<()> {
	for line in std::str::from_utf8(bytes)?.lines().map(str::trim) {
		if line.is_empty() || line.starts_with('#') {
			continue;
		}
		let key = line
			.split_once('=')
			.and_then(|(k, _)| k.strip_prefix("GLOWCAP_ROOMS_BOT_"));
		if !matches!(
			key,
			Some(
				"MODEL"
					| "EFFORT"
					| "HARNESS"
					| "PERMISSION"
					| "SESSION_SCOPE"
					| "EXTENSIONS"
					| "WATCH_DETAIL"
					| "WORKDIR"
			)
		) {
			return Err("bot.env has additional settings. Move them to the private Compose override before adopting this member".into());
		}
	}
	Ok(())
}

pub fn project_dir(name: &str) -> String {
	format!("/workspace/{name}")
}

impl Bot {
	fn workdir(&self) -> String {
		self.project
			.as_deref()
			.map_or_else(|| "/bot-state/agent-workspace".into(), project_dir)
	}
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
	pub fn verify(&self, report: &Value) -> Result<()> {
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
			|| saved["workdir"] != self.workdir()
		{
			return Err("Bot settings differ from the target. Check Compose overrides and restart the bot with the saved settings".into());
		}
		Ok(())
	}
	pub fn nickname<'a>(&'a self, key: &'a str) -> &'a str {
		self.nickname.as_deref().unwrap_or(key)
	}
	pub fn validate(&self) -> Result<()> {
		match (self.harness.as_str(), self.permission.as_str()) {
			("claude", "safe") | ("claude" | "codex" | "pi", "full") => {}
			_ => return Err("choose safe or full for Claude and full for Codex or Pi".into()),
		}
		// Values are written to both a Compose environment and an env file.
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
		if let Some(name) = &self.project
			&& (name.is_empty()
				|| name.len() > 64
				|| !name.as_bytes()[0].is_ascii_alphanumeric()
				|| !name
					.bytes()
					.all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_')))
		{
			return Err("use a local project name, not a path".into());
		}
		Ok(())
	}

	pub fn files(&self) -> Vec<(&'static str, Vec<u8>)> {
		// The generated overlay is last in Compose precedence. An earlier
		// override's environment cannot silently supersede bot.env.
		let workdir = self.project.as_ref().map(|_| self.workdir());
		// Keep bot.env deterministic without building a second settings map.
		let settings = [
			("EXTENSIONS", Some("none")),
			("HARNESS", Some(self.harness.as_str())),
			("MODEL", self.model.as_deref()),
			("EFFORT", self.effort.as_deref()),
			("PERMISSION", Some(self.permission.as_str())),
			("SESSION_SCOPE", Some("bot")),
			("WATCH_DETAIL", Some("outline")),
			("WORKDIR", workdir.as_deref()),
		];
		let mut compose = json!({"services":{"bot":{}}});
		let mut command = vec!["--dir=/bot-state"];
		if self.model.is_none() {
			command.push("--no-model");
		}
		if self.effort.is_none() {
			command.push("--no-effort");
		}
		if let (Some(project), Some(target)) = (&self.project, &workdir) {
			compose["services"]["bot"]["volumes"] = json!([{"type":"bind","source":format!("./projects/{project}"),"target":target,"bind":{"create_host_path":false}}]);
		} else {
			// Omitting WORKDIR would reuse the path saved by the previous
			// process, even after its project mount has been removed.
			command.push("--no-workdir");
		}
		compose["services"]["bot"]["command"] = json!(command);
		let mut env = String::with_capacity(256);
		for (field, value) in settings {
			let Some(value) = value else { continue };
			let key = format!("GLOWCAP_ROOMS_BOT_{field}");
			env.push_str(&key);
			env.push('=');
			env.push_str(value);
			env.push('\n');
			compose["services"]["bot"]["environment"][key] = Value::from(value);
		}
		vec![
			("bot.env", env.into_bytes()),
			("workspace.compose.yml", compose.to_string().into_bytes()),
		]
	}
}
#[cfg(test)]
mod tests {
	use super::*;

	fn bot(project: &str) -> Bot {
		Bot {
			operators: vec![],
			model: None,
			effort: None,
			nickname: None,
			harness: "claude".into(),
			permission: Permission::Safe,
			project: Some(project.into()),
		}
	}

	#[test]
	fn only_named_projects_and_explicit_permissions_reach_compose() {
		for name in ["", ".", "..", "/etc", "a/b", "x\nY=1", "a:b", "$HOME", "-x"] {
			assert!(bot(name).validate().is_err());
		}
		assert!(check_environment(b"EXTRA=keep").is_err());
		assert!(check_environment(b"GLOWCAP_ROOMS_BOT_HARNESS=pi\n").is_ok());
		let mut spec = bot("repo");
		spec.harness = "pi".into();
		assert!(spec.validate().is_err());
		spec.permission = Permission::Full;
		spec.validate().unwrap();
		let files = spec.files();
		let mount: Value = serde_json::from_slice(&files[1].1).unwrap();
		assert_eq!(mount["services"]["bot"]["volumes"][0]["source"], "./projects/repo");
		for line in std::str::from_utf8(&files[0].1).unwrap().lines() {
			let (key, value) = line.split_once('=').unwrap();
			assert_eq!(mount["services"]["bot"]["environment"][key], value);
		}
	}
	#[test]
	fn agent_options_are_data_in_both_compose_inputs() {
		let mut spec = bot("repo");
		for invalid in ["", "$HOME", "a\nb=1", "two words", "value#comment"] {
			spec.effort = Some(invalid.into());
			assert!(spec.validate().is_err());
		}
		spec.model = Some("local/example[1m]".into());
		spec.effort = Some("high".into());
		spec.validate().unwrap();
		let files = spec.files();
		check_environment(&files[0].1).unwrap();
		let overlay: Value = serde_json::from_slice(&files[1].1).unwrap();
		let service = &overlay["services"]["bot"];
		assert_eq!(service["command"], json!(["--dir=/bot-state"]));
		assert_eq!(service["environment"]["GLOWCAP_ROOMS_BOT_MODEL"], "local/example[1m]");
		assert_eq!(service["environment"]["GLOWCAP_ROOMS_BOT_EFFORT"], "high");
	}

	#[test]
	fn removing_a_project_clears_the_stored_workdir() {
		let mut spec = bot("repo");
		spec.project = None;
		let files = spec.files();
		let overlay: Value = serde_json::from_slice(&files[1].1).unwrap();
		assert_eq!(
			overlay["services"]["bot"]["command"],
			json!(["--dir=/bot-state", "--no-model", "--no-effort", "--no-workdir"])
		);
		assert!(overlay["services"]["bot"]["volumes"].is_null());
	}
	#[test]
	fn a_saved_permission_does_not_prove_the_running_permission() {
		let mut report = json!({
			"status":{"harness":"claude","permission":"full"},
			"agent":{
				"harness":"claude","permission":"safe","session_scope":"bot",
				"extensions":"none","watch_detail":"outline","workdir":"/workspace/repo"
			}
		});
		assert!(bot("repo").verify(&report).is_err());
		let mut full = bot("repo");
		full.permission = Permission::Full;
		assert!(full.preflight(&report).is_err());
		report["status"]["permission"] = json!("safe");
		assert!(bot("repo").verify(&report).is_ok());
		assert!(full.preflight(&report).is_err());
		report["agent"]["permission"] = json!("full");
		assert!(full.preflight(&report).is_err());
		report["status"]["permission"] = json!("full");
		assert!(full.verify(&report).is_ok());
		for source in ["agent", "status"] {
			for (key, value) in [
				("harness", json!("pi")),
				("model", json!(false)),
				("effort", json!("low")),
			] {
				let mut drift = report.clone();
				drift[source][key] = value;
				assert!(full.verify(&drift).is_err(), "{source}.{key}");
			}
		}
		assert!(bot("repo").preflight(&report).is_ok());
	}
}
