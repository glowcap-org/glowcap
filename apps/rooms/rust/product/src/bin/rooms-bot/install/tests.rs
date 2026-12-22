use super::*;
use crate::bot::{
	harness::Permission,
	link::{EXAMPLE, Link},
	store::Store,
};
use rooms_testing::scratch::Scratch;

fn prepared(dir: &Path) -> PathBuf {
	let store = Store::open(dir).unwrap();
	// The installer checks executable metadata without starting the program.
	let executable = std::env::current_exe().unwrap();
	Config {
		harness: "claude".into(),
		model: None,
		effort: None,
		permission: Permission::Safe,
		extensions: Default::default(),
		watch_detail: Default::default(),
		deadline_secs: 600,
		glowcap: executable.clone(),
		conversation_limit: 60,
		instructions: None,
		workdir: None,
		session_scope: Default::default(),
	}
	.save(&store)
	.unwrap();
	Link::parse(EXAMPLE).unwrap().save(&store).unwrap();
	executable
}

fn request(dir: &Path) -> Request {
	Request::parse(&json!({"verb":"install","state":dir,"named":{},"arguments":[]}).to_string()).unwrap()
}

#[test]
fn the_service_file_is_exactly_recognized_and_paths_round_trip() {
	let id = "glowcap-rooms-bot-helper-test.service";
	let dir = "/tmp/a \"quote\" %x $HOME";
	let launcher = "/opt/my glowcap/100%/cli";
	let path = "/usr/bin:/opt/a \"b\":/opt/100%";
	let unit = systemd::render(id, launcher, dir, path).unwrap();
	assert!(unit.contains("ExecStart=:\"/opt/my glowcap/100%%/cli\""));
	assert!(unit.contains("Environment=\"PATH=/usr/bin:/opt/a \\\"b\\\":/opt/100%%\""));
	assert!(systemd::owned(id, unit.as_bytes()));
	assert!(!systemd::owned("other.service", unit.as_bytes()));
	assert!(!systemd::owned(id, format!("{unit}# edited\n").as_bytes()));
	assert!(!systemd::owned(
		id,
		unit.replace("my glowcap", "other glowcap").as_bytes()
	));
}

#[test]
fn invalid_environment_is_refused_before_any_file_effect() {
	let temp = Scratch::create("service-invalid");
	let dir = temp.join("bot");
	let service = temp.join("service");
	let executable = prepared(&dir);
	let missing = temp.join("missing");
	let target = Target::new(Manager::Systemd, &dir, &service).unwrap();
	for (launcher, path, reason) in [
		(missing.as_path(), "/usr/bin", "complete glowcap installation"),
		(
			executable.as_path(),
			"/usr/bin:relative",
			"PATH of absolute directories",
		),
		(
			executable.as_path(),
			missing.to_str().unwrap(),
			"no executable of that name",
		),
	] {
		let error = install(&request(&dir), &target, Some(launcher), OsStr::new(path)).unwrap_err();
		assert!(error.to_string().contains(reason), "{error}");
		assert!(!service.exists());
	}
	let bad = temp.join(OsStr::from_bytes(b"service-\xff"));
	assert!(Target::new(Manager::Systemd, &dir, &bad).is_err());
	assert!(!bad.exists());
	for c in ['\u{fdd0}', '\u{1ffff}'] {
		// Some filesystems reject noncharacters before the installer sees them.
		let path = temp.join(format!("glowcap-{c}"));
		assert!(text(&path, "installed glowcap executable").is_err());
	}
	let launcher = temp.join("glowcap\nservice");
	std::os::unix::fs::symlink(executable, &launcher).unwrap();
	let error = install(&request(&dir), &target, Some(&launcher), OsStr::new("/usr/bin")).unwrap_err();
	assert!(error.to_string().contains("without control characters"), "{error}");
	assert!(!service.exists());
}

#[test]
fn a_symlink_alias_installs_and_removes_the_same_service() {
	use std::os::unix::fs::symlink;
	let temp = Scratch::create("service-alias");
	let dir = temp.join("bot");
	let executable = prepared(&dir);
	let alias = temp.join("alias[1]");
	symlink(&dir, &alias).unwrap();
	let agent = temp.join("claude-agent-acp");
	symlink(&executable, &agent).unwrap();
	let path = agent.parent().unwrap().as_os_str();
	let service = temp.join("test login's services");
	let canonical = Target::new(Manager::Systemd, &dir, &service).unwrap();
	let target = Target::new(Manager::Systemd, &alias, &service).unwrap();
	assert_eq!(canonical.file, target.file);
	let do_install = || install(&request(&alias), &target, Some(&executable), path).unwrap();
	let first = do_install();
	assert_eq!(first["written"], true);
	assert_eq!(do_install()["written"], false);
	assert_eq!(
		first["start"],
		format!("systemctl --user enable --now {}", shell(&target.file))
	);
	assert_eq!(first["stop"], format!("systemctl --user disable --now {}", target.id));
	fs::rename(&dir, temp.join("moved")).unwrap();
	let original = Target::new(Manager::Systemd, Path::new(&canonical.bot), &service).unwrap();
	assert_eq!(uninstall(&original).unwrap()["removed"], true);
	assert_eq!(uninstall(&original).unwrap()["removed"], false);
}

#[test]
fn a_foreign_entry_is_preserved_and_a_fifo_never_blocks() {
	use nix::{sys::stat::Mode, unistd::mkfifo};
	use std::os::unix::fs::symlink;
	let temp = Scratch::create("service-foreign");
	let dir = temp.join("bot");
	let service = temp.join("service");
	fs::create_dir_all(&service).unwrap();
	let target = Target::new(Manager::Systemd, &dir, &service).unwrap();
	for kind in ["foreign file", "symlink", "named pipe"] {
		match kind {
			"foreign file" => fs::write(target.file(), "[Service]\nExecStart=/bin/true\n").unwrap(),
			"symlink" => symlink("/bin/true", target.file()).unwrap(),
			_ => mkfifo(target.file(), Mode::S_IRUSR).unwrap(),
		}
		assert!(uninstall(&target).is_err(), "{kind}");
		assert!(target.file().symlink_metadata().is_ok(), "{kind}");
		fs::remove_file(target.file()).unwrap();
	}
}

#[test]
fn an_oversized_unit_does_not_create_a_login_directory() {
	use std::os::unix::fs::symlink;
	let temp = Scratch::create("service-oversized");
	let dir = temp.join("bot");
	let executable = prepared(&dir);
	let agent = temp.join("claude-agent-acp");
	symlink(&executable, &agent).unwrap();
	let path = format!("{}:{}", temp.display(), "/example:".repeat(8_000));
	let path = path.trim_end_matches(':');
	let service = temp.join("absent-service-directory");
	let target = Target::new(Manager::Systemd, &dir, &service).unwrap();
	let error = install(&request(&dir), &target, Some(&executable), OsStr::new(path)).unwrap_err();
	assert!(
		error.to_string().contains("generated service file is too large"),
		"{error}"
	);
	assert!(!service.exists());
}

#[test]
fn launchd_rejects_the_encoded_size_before_creating_a_login_directory() {
	use std::os::unix::fs::symlink;
	let temp = Scratch::create("launchd-encoded-size");
	let dir = temp.join("bot");
	let executable = prepared(&dir);
	symlink(&executable, temp.join("claude-agent-acp")).unwrap();
	let path = format!("{}:/{}", temp.display(), "&".repeat(16_000));
	let service = temp.join("LaunchAgents");
	let target = Target::new(Manager::Launchd, &dir, &service).unwrap();
	assert!(target.id.starts_with("org.glowcap.rooms-bot.bot-"));
	assert!(target.file.ends_with(".plist"));
	let error = install(&request(&dir), &target, Some(&executable), OsStr::new(&path)).unwrap_err();
	assert!(
		error.to_string().contains("generated service file is too large"),
		"{error}"
	);
	assert!(!service.exists());
}
