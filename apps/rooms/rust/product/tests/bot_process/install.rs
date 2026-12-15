//! Install a live bot into a separate login and verify the package launcher
//! owns the service. No host service manager or login files are changed.
use super::{captp::World, session_rig::ready};
use serde_json::{Value, json};
use std::{fs, os::unix::fs::symlink, path::Path, process::Command};

#[test]
fn a_configured_bot_installs_beside_its_package_launcher() {
	let world = World::new("bot-login-service");
	let rig = &world.rig;
	let scratch = rig.dir.parent().unwrap();
	let prefix = scratch.join("package");
	let libexec = prefix.join("libexec");
	let bin = prefix.join("bin");
	fs::create_dir_all(&libexec).unwrap();
	fs::create_dir_all(&bin).unwrap();
	let helper = libexec.join("rooms-bot");
	for (source, name) in [
		(env!("CARGO_BIN_EXE_rooms-bot"), "rooms-bot"),
		(
			env!("CARGO_BIN_EXE_rooms-bot-scripted-agent"),
			"rooms-bot-scripted-agent",
		),
	] {
		fs::copy(source, libexec.join(name)).unwrap();
	}
	let launcher = bin.join("glowcap");
	symlink("/bin/true", &launcher).unwrap();
	let home = scratch.join("login");
	let control = |verb| {
		let body = json!({"verb":verb,"state":rig.dir,"named":{},"arguments":[]});
		let output = Command::new(&helper)
			.args(["control", &body.to_string()])
			.env("HOME", &home)
			.env_remove("XDG_CONFIG_HOME")
			.env("PATH", "/usr/bin:/bin")
			.output()
			.unwrap();
		let value: Value = serde_json::from_slice(&output.stdout)
			.unwrap_or_else(|error| panic!("{error}: {}", String::from_utf8_lossy(&output.stderr)));
		(value, output.status.success())
	};
	let (refused, ok) = control("install");
	assert!(
		!ok && refused["error"]["message"].as_str().unwrap().contains("bot serve"),
		"{refused}"
	);
	assert!(!home.exists());
	assert!(world.serve().stop().success());
	let (installed, ok) = control("install");
	assert!(ok, "{installed}");
	let file = Path::new(installed["file"].as_str().unwrap());
	assert!(file.starts_with(&home));
	if cfg!(target_os = "macos") {
		let conversion = Command::new("/usr/bin/plutil")
			.args(["-convert", "json", "-o", "-", "--"])
			.arg(file)
			.output()
			.unwrap();
		assert!(
			conversion.status.success(),
			"{}",
			String::from_utf8_lossy(&conversion.stderr)
		);
		let plist: Value = serde_json::from_slice(&conversion.stdout).unwrap();
		let label = installed["service"].as_str().unwrap();
		assert_eq!(plist["Label"], label);
		assert_eq!(file, home.join("Library/LaunchAgents").join(format!("{label}.plist")));
		assert_eq!(
			plist["ProgramArguments"],
			json!([
				launcher,
				"apps",
				"rooms",
				"bot",
				"serve",
				"--login-service",
				"--dir",
				installed["dir"]
			])
		);
		assert_eq!(plist["EnvironmentVariables"], json!({"PATH":"/usr/bin:/bin"}));
		assert_eq!(plist["KeepAlive"], json!({"SuccessfulExit": false}));
		assert_eq!(installed["stop"], format!("launchctl bootout gui/$(id -u)/{label}"));
		assert_eq!(installed["inspect"], format!("launchctl print gui/$(id -u)/{label}"));
	}
	let unit = fs::read_to_string(file).unwrap();
	assert!(unit.contains(launcher.to_str().unwrap()), "{unit}");
	assert!(!unit.contains(rig.glowcap().to_str().unwrap()), "{unit}");
	assert!(!unit.contains("session.link"));
	assert!(unit.contains("--login-service"), "{unit}");
	#[cfg(target_os = "linux")]
	assert!(unit.contains("RestartPreventExitStatus=78"), "{unit}");
	let body = json!({
		"verb": "serve", "state": rig.dir,
		"named": {"login-service": ["true"]}, "arguments": []
	});
	let mut serving = Command::new(&helper);
	serving
		.args(["control", &body.to_string()])
		.env("GLOWCAP_ROOMS_BOT_HARNESS", "unknown-harness")
		.env("GLOWCAP_ROOMS_BOT_LINK", "-");
	let (mut process, harness) = ready(serving, "ROOMS-BOT-SERVING ");
	assert_eq!(harness, "scripted");
	process.signal("-TERM");
	// This configuration now needs an operator. A manager must not restart it
	// endlessly, and the reason has to survive the failed start.
	let stored_front = rig.glowcap();
	let held = stored_front.with_extension("held");
	fs::rename(&stored_front, &held).unwrap();
	let stopped = Command::new(&helper)
		.args(["control", &body.to_string()])
		.output()
		.unwrap();
	fs::rename(&held, &stored_front).unwrap();
	let terminal = if cfg!(target_os = "macos") { 0 } else { 78 };
	assert_eq!(stopped.status.code(), Some(terminal), "{stopped:?}");
	let failure: Value = serde_json::from_slice(&stopped.stdout).unwrap();
	assert_eq!(failure["error"]["class"], "config");
	let log = fs::read_to_string(rig.dir.join("bot.log")).unwrap();
	assert!(log.contains("login service stopped") && log.contains("not an existing executable"));

	let (again, ok) = control("install");
	assert!(ok && again["written"] == false, "{again}");
	let (removed, ok) = control("uninstall");
	assert!(ok && removed["removed"] == true, "{removed}");
	assert!(!file.exists());
}
