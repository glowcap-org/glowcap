//! Install a live bot into a separate login and verify the package launcher
//! owns the service. No host service manager or login files are changed.
use super::captp::World;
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
		(env!("CARGO_BIN_EXE_rooms-bot-fake-harness"), "rooms-bot-fake-harness"),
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
	let unit = fs::read_to_string(file).unwrap();
	assert!(unit.contains(launcher.to_str().unwrap()), "{unit}");
	assert!(!unit.contains(rig.glowcap().to_str().unwrap()), "{unit}");
	assert!(!unit.contains("session.link"));
	let (again, ok) = control("install");
	assert!(ok && again["written"] == false, "{again}");
	let (removed, ok) = control("uninstall");
	assert!(ok && removed["removed"] == true, "{removed}");
	assert!(!file.exists());
}
