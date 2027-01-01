//! Compose service settings and the matching environment file.
use super::{Result, profile::Bot};
use serde_json::{Value, json};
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
			return Err("bot.env has additional settings. The host administrator must move them to the private Compose override before this member can be adopted".into());
		}
	}
	Ok(())
}

fn project_dir(name: &str) -> String {
	format!("/workspace/{name}")
}

pub(super) fn workdir(spec: &Bot) -> String {
	spec.project
		.as_deref()
		.map_or_else(|| "/bot-state/agent-workspace".into(), project_dir)
}
pub(super) fn files(spec: &Bot) -> Vec<(&'static str, Vec<u8>)> {
	// The generated overlay is last in Compose precedence. An earlier
	// override's environment cannot silently supersede bot.env.
	let workdir = spec.project.as_ref().map(|_| workdir(spec));
	// Keep bot.env deterministic without building a second settings map.
	let settings = [
		("EXTENSIONS", Some("none")),
		("HARNESS", Some(spec.harness.as_str())),
		("MODEL", spec.model.as_deref()),
		("EFFORT", spec.effort.as_deref()),
		("PERMISSION", Some(spec.permission.as_str())),
		("SESSION_SCOPE", Some("bot")),
		("WATCH_DETAIL", Some("outline")),
		("WORKDIR", workdir.as_deref()),
	];
	let mut compose = json!({"services":{"bot":{}}});
	let mut command = vec!["--dir=/bot-state"];
	if spec.model.is_none() {
		command.push("--no-model");
	}
	if spec.effort.is_none() {
		command.push("--no-effort");
	}
	if let (Some(project), Some(target)) = (&spec.project, &workdir) {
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
#[cfg(test)]
mod tests {
	use super::*;
	use rooms_product::bot_settings::Permission;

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
		let files = files(&spec);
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
		let files = files(&spec);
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
		let files = files(&spec);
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
		assert!(bot("repo").verify(&report, "/workspace/repo").is_err());
		let mut full = bot("repo");
		full.permission = Permission::Full;
		assert!(full.preflight(&report).is_err());
		report["status"]["permission"] = json!("safe");
		assert!(bot("repo").verify(&report, "/workspace/repo").is_ok());
		assert!(full.preflight(&report).is_err());
		report["agent"]["permission"] = json!("full");
		assert!(full.preflight(&report).is_err());
		report["status"]["permission"] = json!("full");
		assert!(full.verify(&report, "/workspace/repo").is_ok());
		for source in ["agent", "status"] {
			for (key, value) in [
				("harness", json!("pi")),
				("model", json!(false)),
				("effort", json!("low")),
			] {
				let mut drift = report.clone();
				drift[source][key] = value;
				assert!(full.verify(&drift, "/workspace/repo").is_err(), "{source}.{key}");
			}
		}
		assert!(bot("repo").preflight(&report).is_ok());
	}
}
