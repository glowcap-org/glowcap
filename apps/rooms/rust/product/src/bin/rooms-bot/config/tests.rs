use super::*;
use rooms_product::bot_settings::MAX_INSTRUCTIONS_BYTES;
use rooms_testing::scratch::Scratch;
use std::os::unix::fs::PermissionsExt;

#[test]
fn a_bounded_number_is_whole_and_in_range() {
	assert_eq!(ranged("1", MAX_LIMIT), Some(1));
	assert_eq!(ranged("0", MAX_LIMIT), None);
	assert_eq!(ranged("100001", MAX_LIMIT), None);
	assert_eq!(ranged("-1", MAX_DEADLINE_SECS), None);
	assert_eq!(ranged("1.5", MAX_DEADLINE_SECS), None);
	assert_eq!(ranged("86400", MAX_DEADLINE_SECS), Some(86_400));
	assert_eq!(ranged("86401", MAX_DEADLINE_SECS), None);
}

#[test]
fn the_help_states_the_defaults_and_bounds() {
	let help = include_str!("../../../../../../../../cli/app/rooms/bot_commands.zig");
	for said in [
		format!("({DEFAULT_DEADLINE_SECS} unless set)"),
		format!("({DEFAULT_CONVERSATION_LIMIT} unless set)"),
		format!(
			"up to {},{:03} bytes",
			MAX_INSTRUCTIONS_BYTES / 1000,
			MAX_INSTRUCTIONS_BYTES % 1000
		),
	] {
		assert!(help.contains(&said), "the CLI help does not say `{said}`");
	}
	assert!(
		help.contains("from 1 up to a day"),
		"the CLI help does not say the deadline's bound"
	);
}

/// A directory holding an executable `glowcap` stand-in, and its path.
fn glowcap() -> (Scratch, String) {
	let dir = Scratch::create("bot-config");
	let path = dir.join("glowcap");
	std::fs::write(&path, "#!/bin/sh\n").unwrap();
	std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
	let text = path.to_str().unwrap().to_owned();
	(dir, text)
}

fn request(named: &str) -> Request {
	Request::parse(&format!(
		r#"{{"verb":"serve","state":"/w","named":{named},"arguments":[]}}"#
	))
	.unwrap()
}

fn stored(glowcap: &str) -> Config {
	Config {
		harness: "scripted".into(),
		model: Some("m1".into()),
		effort: None,
		permission: Permission::Full,
		extensions: Extensions::None,
		watch_detail: Detail::Outline,
		deadline_secs: 30,
		glowcap: glowcap.into(),
		conversation_limit: DEFAULT_CONVERSATION_LIMIT,
		instructions: None,
		workdir: None,
		session_scope: Default::default(),
	}
}

#[test]
fn the_first_serve_names_a_harness_and_the_glowcap_path() {
	let (_dir, path) = glowcap();
	assert!(Config::resolve(None, &request("{}")).is_err());
	assert!(Config::resolve(None, &request(r#"{"harness":["scripted"]}"#)).is_ok() == installed_glowcap().is_some());
	let first = Config::resolve(
		None,
		&request(&format!(r#"{{"harness":["scripted"],"glowcap":["{path}"]}}"#)),
	)
	.unwrap();
	assert_eq!(first.permission, Permission::Safe);
	assert_eq!(first.deadline_secs, DEFAULT_DEADLINE_SECS);
}

#[test]
fn a_glowcap_path_that_is_not_an_executable_file_is_refused() {
	let (dir, path) = glowcap();
	let plain = dir.join("plain");
	std::fs::write(&plain, "").unwrap();
	std::fs::set_permissions(&plain, std::fs::Permissions::from_mode(0o644)).unwrap();
	let folder = dir.join("folder");
	std::fs::create_dir(&folder).unwrap();
	for refused in [dir.join("missing"), plain, folder, dir.to_path_buf()] {
		let flags = format!(r#"{{"harness":["scripted"],"glowcap":["{}"]}}"#, refused.display());
		assert!(
			matches!(Config::resolve(None, &request(&flags)), Err(Error::Config(_))),
			"{}",
			refused.display()
		);
	}
	// A stored path that stopped being one is refused as well.
	std::fs::remove_file(&path).unwrap();
	assert!(matches!(
		Config::resolve(Some(stored(&path)), &request("{}")),
		Err(Error::Config(_))
	));
}

#[test]
fn a_shared_workdir_must_be_a_directory_outside_bot_state() {
	let root = Scratch::create("bot-workdir-config");
	let state = root.join("state");
	let project = root.join("project");
	std::fs::create_dir(&state).unwrap();
	std::fs::create_dir(&project).unwrap();
	let alias = root.join("alias");
	std::os::unix::fs::symlink(&project, &alias).unwrap();
	let at = |path: &Path| {
		let mut request = request(&serde_json::json!({"workdir": [path]}).to_string());
		request.state = state.clone();
		request
	};
	assert_eq!(
		Config::working_directory(None, &at(&alias)).unwrap(),
		Some(project.canonicalize().unwrap())
	);
	for path in [root.as_ref(), state.as_path(), &root.join("missing")] {
		assert!(
			Config::working_directory(None, &at(path)).is_err(),
			"{}",
			path.display()
		);
	}
}

#[test]
fn a_serve_without_flags_reuses_the_stored_settings() {
	let (_dir, path) = glowcap();
	assert_eq!(
		Config::resolve(Some(stored(&path)), &request("{}")).unwrap(),
		stored(&path)
	);
	let changed = Config::resolve(
		Some(stored(&path)),
		&request(r#"{"deadline":["60"],"permission":["safe"]}"#),
	)
	.unwrap();
	assert_eq!((changed.deadline_secs, changed.permission), (60, Permission::Safe));
	assert_eq!(changed.model.as_deref(), Some("m1"));
}

#[test]
fn a_harness_that_cannot_enforce_safe_is_refused_by_name_before_any_turn() {
	let (_dir, path) = glowcap();
	let Err(Error::Config(reason)) = Config::resolve(
		None,
		&request(&format!(
			r#"{{"harness":["pi"],"permission":["safe"],"glowcap":["{path}"]}}"#
		)),
	) else {
		panic!("pi accepted --permission safe");
	};
	assert!(
		reason.contains("--harness pi") && reason.contains("--permission safe"),
		"{reason}"
	);
	let full = request(&format!(
		r#"{{"harness":["pi"],"permission":["full"],"glowcap":["{path}"]}}"#
	));
	assert!(Config::resolve(None, &full).is_ok());
	// A stored safe configuration is refused the same way when the harness changes.
	let stored = Config {
		permission: Permission::Safe,
		watch_detail: Detail::Outline,
		..stored(&path)
	};
	assert!(Config::resolve(Some(stored), &request(r#"{"harness":["pi"]}"#)).is_err());
}

#[test]
fn pi_carries_one_session_with_or_without_what_its_operator_installed() {
	let (_dir, path) = glowcap();
	let config = Config {
		harness: "pi".into(),
		..stored(&path)
	};
	let shared = request(r#"{"session-scope":["bot"]}"#);
	assert!(Config::resolve(Some(config.clone()), &shared).unwrap().shared_session());
	let installed = Config {
		extensions: Extensions::Installed,
		..config
	};
	assert!(Config::resolve(Some(installed), &shared).unwrap().shared_session());
}

#[test]
fn settings_saved_by_an_earlier_version_are_refused_with_the_one_edit_that_fixes_them() {
	let (_dir, path) = glowcap();
	let whole = serde_json::to_value(stored(&path)).unwrap();
	let mut document = whole.clone();
	for (name, _) in ADDED {
		document.as_object_mut().unwrap().remove(name);
	}
	let Err(Error::Config(reason)) = Config::decode(document.clone()) else {
		panic!("settings that lack what this bot stores were read");
	};
	assert!(
		reason.contains("add \"watch_detail\": \"outline\" and \"extensions\": \"none\""),
		"{reason}"
	);
	// A field no longer read is named in the same refusal, so one edit settles both.
	document
		.as_object_mut()
		.unwrap()
		.insert("detail".into(), "outline".into());
	let Err(Error::Config(reason)) = Config::decode(document) else {
		panic!("settings that hold a field this bot does not read were read");
	};
	assert!(
		reason.contains("\"extensions\": \"none\", each") && reason.contains("and delete detail"),
		"{reason}"
	);
	// Each line adds what a first start stores when the operator names no choice.
	let fresh = Config::resolve(
		None,
		&request(&format!(r#"{{"harness":["claude"],"glowcap":["{path}"]}}"#)),
	)
	.unwrap();
	let stored = serde_json::to_value(&fresh).unwrap();
	for (name, value) in ADDED {
		assert_eq!(*value, stored[name].to_string(), "{name}");
	}
	assert_eq!(Config::decode(whole).unwrap().watch_detail, Detail::Outline);
}

#[test]
fn an_agent_loads_what_its_operator_installed_only_where_its_adapter_can() {
	let (_dir, path) = glowcap();
	let asked = |harness: &str, extensions: &str| {
		request(&format!(
			r#"{{"harness":["{harness}"],"permission":["full"],"extensions":["{extensions}"],"glowcap":["{path}"]}}"#
		))
	};
	let loads = Config::resolve(None, &asked("pi", "installed")).unwrap();
	assert_eq!(loads.extensions, Extensions::Installed);
	// A later start that names no choice keeps the stored one.
	let kept = Config::resolve(Some(loads), &request("{}")).unwrap();
	assert_eq!(kept.extensions, Extensions::Installed);
	for harness in ["claude", "codex"] {
		assert!(Config::resolve(None, &asked(harness, "installed")).is_ok(), "{harness}");
	}
	assert!(Config::resolve(None, &asked("claude", "none")).is_ok());
	// What its operator installed can do anything, so a safe Claude Code
	// loads none of it.
	let safe = request(&format!(
		r#"{{"harness":["claude"],"permission":["safe"],"extensions":["installed"],"glowcap":["{path}"]}}"#
	));
	let Err(Error::Config(reason)) = Config::resolve(None, &safe) else {
		panic!("claude was let load what a safe run cannot hold");
	};
	assert!(
		reason.starts_with(
			"--harness claude cannot run with --permission safe, --extensions installed and --session-scope conversation"
		),
		"{reason}"
	);
}

/// The bot starts no external agent, so `serve` refuses each setting that
/// would shape a started one instead of storing a choice nothing holds.
#[test]
fn an_external_agent_is_refused_the_settings_the_bot_cannot_hold() {
	let (_dir, path) = glowcap();
	let asked = |extra: &str| {
		request(&format!(
			r#"{{"harness":["external"],"permission":["full"],"glowcap":["{path}"]{extra}}}"#
		))
	};
	let held = r#","extensions":["installed"],"session-scope":["bot"]"#;
	assert!(Config::resolve(None, &asked(held)).is_ok());
	for (extra, word) in [
		(r#","session-scope":["bot"]"#, "--extensions installed"),
		(r#","extensions":["installed"]"#, "--session-scope bot"),
		(&format!(r#"{held},"model":["m"]"#) as &str, "--model"),
		(&format!(r#"{held},"effort":["high"]"#) as &str, "--effort"),
	] {
		let Err(Error::Config(reason)) = Config::resolve(None, &asked(extra)) else {
			panic!("an external agent was let run with {extra}");
		};
		assert!(reason.contains(word), "{reason}");
	}
	// A bot that ran another agent with a model moves here without it,
	// because that model was the other agent's.
	let moved = Config::resolve(Some(stored(&path)), &asked(held)).unwrap();
	assert_eq!((moved.harness.as_str(), moved.model), ("external", None));
}

#[test]
fn bad_values_are_refused_by_name() {
	let (_dir, path) = glowcap();
	for flags in [
		r#"{"deadline":["0"]}"#,
		r#"{"deadline":["soon"]}"#,
		r#"{"permission":["root"]}"#,
		r#"{"extensions":["all"]}"#,
		r#"{"harness":["nope"]}"#,
	] {
		assert!(
			matches!(
				Config::resolve(Some(stored(&path)), &request(flags)),
				Err(Error::Config(_))
			),
			"{flags}"
		);
	}
}

/// The member's Compose file and the guide that sets up members name the
/// settings' variables, and the installed tree their check
/// (`member_compose.py`) reads holds no Rust source, so both are held to
/// `FLAGS` here.
#[test]
fn the_member_file_names_only_variables_serve_reads() {
	let read: Vec<String> = variable_flags()
		.iter()
		.map(|flag| format!("GLOWCAP_ROOMS_BOT_{}", flag.to_uppercase().replace('-', "_")))
		.collect();
	for (name, text) in [
		(
			"member.compose.yml",
			include_str!("../../../../../../web/deploy/member.compose.yml"),
		),
		("members.md", include_str!("../../../../../../web/deploy/members.md")),
	] {
		let named: Vec<&str> = text
			.split(|c: char| !(c.is_ascii_alphanumeric() || c == '_'))
			.filter(|word| word.starts_with("GLOWCAP_ROOMS_BOT_"))
			.collect();
		assert!(!named.is_empty(), "{name} names no setting");
		for word in named {
			assert!(
				read.iter().any(|name| name == word),
				"{name}: {word} is not a setting serve reads"
			);
		}
	}
}

#[test]
fn a_variable_never_raises_a_safe_bot_to_full_and_the_flag_does() {
	let (_dir, path) = glowcap();
	let safe = Config {
		permission: Permission::Safe,
		watch_detail: Detail::Outline,
		..stored(&path)
	};
	let env = |name: &str| (name == "GLOWCAP_ROOMS_BOT_PERMISSION").then(|| "full".to_owned());
	let by_variable = request("{}").with_environment(&FLAGS, env);
	let Err(Error::Config(reason)) = Config::resolve(Some(safe.clone()), &by_variable) else {
		panic!("a variable raised a safe bot to full");
	};
	assert!(reason.contains("--permission full"), "{reason}");
	let by_flag = request(r#"{"permission":["full"]}"#).with_environment(&FLAGS, env);
	assert_eq!(
		Config::resolve(Some(safe), &by_flag).unwrap().permission,
		Permission::Full
	);
	// A first serve, with nothing stored, takes the variable.
	let first = request(&format!(r#"{{"harness":["scripted"],"glowcap":["{path}"]}}"#)).with_environment(&FLAGS, env);
	assert_eq!(Config::resolve(None, &first).unwrap().permission, Permission::Full);
}

#[test]
fn the_flag_that_drops_instructions_wins_over_the_variable_that_names_them() {
	let (_dir, path) = glowcap();
	let env = |name: &str| (name == "GLOWCAP_ROOMS_BOT_INSTRUCTIONS").then(|| "/not/read".to_owned());
	let dropped = request(r#"{"no-instructions":["true"]}"#).with_environment(&FLAGS, env);
	assert_eq!(
		Config::resolve(Some(stored(&path)), &dropped).unwrap().instructions,
		None
	);
	let named = request(r#"{"no-instructions":["true"],"instructions":["/not/read"]}"#);
	assert!(matches!(
		Config::resolve(Some(stored(&path)), &named),
		Err(Error::Usage(_))
	));
}

#[test]
fn a_stored_document_with_fields_this_bot_does_not_read_names_every_one() {
	let (_dir, path) = glowcap();
	let document = serde_json::to_value(stored(&path)).unwrap();
	assert_eq!(Config::decode(document.clone()).unwrap(), stored(&path));
	let mut extra = document;
	extra["unread_b"] = serde_json::json!(["a"]);
	extra["unread_a"] = serde_json::json!(3);
	let Err(Error::Config(reason)) = Config::decode(extra) else {
		panic!("fields this bot does not read were accepted");
	};
	assert_eq!(
		reason,
		"config.json in the bot directory does not hold the settings this bot reads. In config.json, delete \
		 unread_a and unread_b, which this bot does not read, then run serve again"
	);
}

#[test]
fn the_conversation_limit_is_stored_and_a_value_out_of_range_is_refused() {
	let (_dir, path) = glowcap();
	let set = Config::resolve(Some(stored(&path)), &request(r#"{"conversation-limit":["5"]}"#)).unwrap();
	assert_eq!(set.conversation_limit, 5);
	assert_eq!(Config::resolve(Some(set.clone()), &request("{}")).unwrap(), set);
	for flags in [r#"{"conversation-limit":["0"]}"#, r#"{"conversation-limit":["many"]}"#] {
		assert!(
			matches!(
				Config::resolve(Some(stored(&path)), &request(flags)),
				Err(Error::Config(_))
			),
			"{flags}"
		);
	}
}

#[test]
fn an_instructions_file_must_be_readable_text_within_the_bound() {
	let (dir, path) = glowcap();
	let file = dir.join("instructions.md");
	let with = |file: &Path| request(&format!(r#"{{"instructions":["{}"]}}"#, file.display()));
	assert!(
		Config::resolve(Some(stored(&path)), &with(&file)).is_err(),
		"a missing file"
	);
	std::fs::write(&file, "x".repeat(MAX_INSTRUCTIONS_BYTES + 1)).unwrap();
	assert!(
		Config::resolve(Some(stored(&path)), &with(&file)).is_err(),
		"a file past the bound"
	);
	std::fs::write(&file, "Answer in French.").unwrap();
	let set = Config::resolve(Some(stored(&path)), &with(&file)).unwrap();
	assert_eq!(set.instructions.as_deref(), Some(file.as_path()));
	assert_eq!(instructions(&file).unwrap(), "Answer in French.");
	let kept = Config::resolve(Some(set.clone()), &request("{}")).unwrap();
	assert_eq!(kept.instructions.as_deref(), Some(file.as_path()));
	let cleared = Config::resolve(Some(set.clone()), &request(r#"{"no-instructions":["true"]}"#)).unwrap();
	assert_eq!(cleared.instructions, None);
	let both = format!(
		r#"{{"no-instructions":["true"],"instructions":["{}"]}}"#,
		file.display()
	);
	assert!(Config::resolve(Some(set), &request(&both)).is_err());
}

#[test]
fn opening_defaults_survive_restart_and_can_be_cleared_explicitly() {
	let (_dir, path) = glowcap();
	let options = request(r#"{"effort":["high"]}"#);
	let configured = Config::resolve(Some(stored(&path)), &options).unwrap();
	let resumed = Config::resolve(Some(configured), &request("{}")).unwrap();
	assert_eq!(resumed.model.as_deref(), Some("m1"));
	assert_eq!(resumed.effort.as_deref(), Some("high"));
	let conflict = request(r#"{"effort":["low"],"no-effort":["true"]}"#);
	assert!(Config::resolve(Some(resumed.clone()), &conflict).is_err());
	let clear = request(r#"{"no-model":["true"],"no-effort":["true"]}"#);
	let cleared = Config::resolve(Some(resumed), &clear).unwrap();
	assert!(cleared.model.is_none() && cleared.effort.is_none());
}
