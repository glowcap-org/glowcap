//! Publish or remove the file for one bot's login service. The operator runs
//! the manager's start and stop commands. The bot's normal state stays with
//! serve, which reads the same saved settings and session link on every start.
mod files;
mod ownership;
mod systemd;

use super::{
	config::{self, Config},
	error::Error,
	harness,
	request::Request,
};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
	ffi::OsStr,
	fs,
	os::unix::ffi::OsStrExt,
	path::{Path, PathBuf},
};

const INSTALL_FLAGS: &[&str] = &["path"];

/// Values which can be returned as JSON and stored in a unit exactly.
fn text(path: &Path, what: &str) -> Result<String, Error> {
	path.to_str()
		.filter(|text| {
			!text
				.chars()
				.any(|c| c.is_control() || matches!(c, '\u{fdd0}'..='\u{fdef}') || (u32::from(c) & 0xffff) >= 0xfffe)
		})
		.map(str::to_owned)
		.ok_or_else(|| {
			Error::Usage(format!(
				"the {what} needs a Unicode path without control characters or noncharacters"
			))
		})
}

fn shell(text: &str) -> String {
	if !text.is_empty()
		&& text
			.bytes()
			.all(|b| b.is_ascii_alphanumeric() || b"_@%+=:,./-".contains(&b))
	{
		text.to_owned()
	} else {
		format!("'{}'", text.replace('\'', "'\\''"))
	}
}

/// The service identity is derived from the real directory, so an alias of a
/// live bot addresses the same service. The canonical name remains usable
/// for removal after the directory itself is gone.
fn bot_directory(dir: &Path) -> Result<PathBuf, Error> {
	match fs::canonicalize(dir) {
		Ok(path) => Ok(path),
		Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
			std::path::absolute(dir).map_err(Error::io("resolving the missing bot directory"))
		}
		Err(error) => Err(Error::io("resolving the bot directory")(error)),
	}
}

fn service_name(dir: &Path) -> String {
	let mut stem = String::new();
	if let Some(name) = dir.file_name() {
		for c in name.to_string_lossy().chars() {
			if stem.len() == 32 {
				break;
			}
			if c.is_ascii_alphanumeric() {
				stem.push(c.to_ascii_lowercase());
			} else if !stem.is_empty() && !stem.ends_with('-') {
				stem.push('-');
			}
		}
	}
	let stem = stem.trim_end_matches('-');
	let stem = if stem.is_empty() { "bot" } else { stem };
	let fingerprint = Sha256::digest(dir.as_os_str().as_bytes());
	let hash = rooms_application::fields::lower_hex(&fingerprint[..12]);
	format!("glowcap-rooms-bot-{stem}-{hash}")
}

struct Target {
	bot: String,
	id: String,
	file: String,
}

impl Target {
	fn new(dir: &Path, service_dir: &Path) -> Result<Self, Error> {
		let dir = bot_directory(dir)?;
		let bot = text(&dir, "bot directory")?;
		let id = format!("{}.service", service_name(&dir));
		let file = text(&service_dir.join(&id), "service file")?;
		Ok(Self { bot, id, file })
	}

	fn file(&self) -> &Path {
		Path::new(&self.file)
	}
}

fn service_path(requested: Option<&str>, inherited: &OsStr) -> Result<String, Error> {
	let path = requested.map(OsStr::new).unwrap_or(inherited);
	if path.is_empty() || std::env::split_paths(path).any(|directory| !directory.is_absolute()) {
		return Err(Error::Usage(
			"the service needs a PATH of absolute directories. Pass --path with that list".into(),
		));
	}
	text(Path::new(path), "service PATH")
}

pub(super) fn run(request: &Request) -> Result<Value, Error> {
	if !cfg!(target_os = "linux") {
		return Err(Error::Usage(
			"login service installation requires Linux with systemd".into(),
		));
	}
	let service_dir = systemd::directory(
		std::env::var_os("HOME").as_deref(),
		std::env::var_os("XDG_CONFIG_HOME").as_deref(),
	)?;
	let target = Target::new(&request.state, &service_dir)?;
	if request.verb == "uninstall" {
		request.only(&[])?;
		return uninstall(&target);
	}
	request.only(INSTALL_FLAGS)?;
	let inherited = std::env::var_os("PATH").unwrap_or_default();
	let launcher = config::installed_glowcap();
	install(request, &target, launcher.as_deref(), &inherited)
}

fn install(
	request: &Request,
	target: &Target,
	launcher: Option<&Path>,
	inherited_path: &OsStr,
) -> Result<Value, Error> {
	let cwd = Path::new(&target.bot);
	let settings = Config::configured(cwd)?.ok_or_else(|| {
		Error::Config(format!(
			"no bot is configured in {}. Run bot serve once with --harness and --link for this directory, then stop it before starting the service",
			target.bot
		))
	})?;
	let launcher = launcher.filter(|path| harness::runnable(path)).ok_or_else(|| {
		Error::Config("the login service needs the executable from a complete glowcap installation".into())
	})?;
	let launcher = text(launcher, "installed glowcap executable")?;
	let path = service_path(request.single("path")?, inherited_path)?;
	// Validate the directory the service will actually open. An alias can
	// have a different spelling from the path the harness puts in its rules.
	let mut launch = request.clone();
	launch.state = cwd.to_path_buf();
	let settings = Config::resolve(Some(settings), &launch)?;
	let agent =
		harness::lookup(&settings.harness, &settings.glowcap).map_err(|error| Error::Config(error.to_string()))?;
	harness::present(&*agent, Some(OsStr::new(&path))).map_err(Error::Config)?;
	let unit = systemd::render(&target.id, &launcher, &target.bot, &path)?;
	let start = systemd::start(&target.file);
	let stop = systemd::stop(&target.id);
	let mut result = json!({
		"ok": true, "file": target.file, "service": target.id, "dir": target.bot,
		"written": false, "start": start, "stop": stop, "inspect": systemd::logs(&target.id)
	});
	let directory = files::prepare(target.file(), unit.len())?;
	match files::existing(target.file())? {
		Some(existing) if existing == unit.as_bytes() => files::settle(&directory)?,
		Some(existing) if systemd::owned(&target.id, &existing) => {
			return Err(Error::Usage(format!(
				"the service settings changed. Run {stop}, then glowcap apps rooms bot uninstall --dir {} before installing again",
				shell(&target.bot)
			)));
		}
		Some(_) => return Err(foreign(target)),
		None => {
			files::publish(&directory, target.file(), unit.as_bytes())?;
			result["written"] = Value::Bool(true);
		}
	}
	Ok(result)
}

fn foreign(target: &Target) -> Error {
	Error::Usage(format!("{} is not a generated service file for this bot", target.file))
}

fn uninstall(target: &Target) -> Result<Value, Error> {
	let mut result = json!({"ok": true, "file": target.file, "service": target.id, "removed": false});
	let Some(directory) = files::lock_existing(target.file())? else {
		return Ok(result);
	};
	let removed = files::remove(&directory, target.file(), |bytes| systemd::owned(&target.id, bytes))?;
	result["removed"] = Value::Bool(removed);
	Ok(result)
}

#[cfg(test)]
mod tests;
