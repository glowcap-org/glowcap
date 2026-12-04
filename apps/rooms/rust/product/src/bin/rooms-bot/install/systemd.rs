//! The systemd user unit and the commands that control it.
use super::{Error, ownership::Stamp, shell};
use crate::bot::serve::{LOGIN_FLAG, TERMINAL_EXIT};
use std::{
	ffi::OsStr,
	path::{Path, PathBuf},
};

pub(super) fn directory(home: Option<&OsStr>, xdg: Option<&OsStr>) -> Result<PathBuf, Error> {
	if let Some(path) = xdg.map(Path::new).filter(|path| path.is_absolute()) {
		return Ok(path.join("systemd/user"));
	}
	let home = home
		.map(Path::new)
		.filter(|path| path.is_absolute())
		.ok_or_else(|| Error::Usage("HOME needs to name an absolute directory for the login service".into()))?;
	Ok(home.join(".config/systemd/user"))
}

pub(super) fn start(file: &str) -> String {
	// An absolute path also works when the invoking shell's XDG_CONFIG_HOME
	// differs from the user manager's environment.
	format!("systemctl --user enable --now {}", shell(file))
}

pub(super) fn stop(id: &str) -> String {
	format!("systemctl --user disable --now {id}")
}

pub(super) fn logs(id: &str) -> String {
	format!("journalctl --user --unit {id}")
}

// The colon ExecStart prefix disables variable substitution. A percent
// specifier still expands in both ExecStart and Environment.
fn quoted(text: &str) -> String {
	format!(
		"\"{}\"",
		text.replace('\\', "\\\\").replace('"', "\\\"").replace('%', "%%")
	)
}

const STAMP: Stamp = Stamp::new("# glowcap Rooms bot login service v1 ", "");

pub(super) fn render(id: &str, launcher: &str, bot: &str, path: &str) -> Result<String, Error> {
	// systemd accepts these in arguments, but rejects them in the executable
	// name even when quoted. Report that before writing the file.
	if launcher.contains(['\'', '"', '\\']) {
		return Err(Error::Config(
			"systemd needs a glowcap executable path without quotes or backslashes. Install glowcap at such a path"
				.into(),
		));
	}
	let body = format!(
		"[Unit]\n\
		 Description=Glowcap Rooms bot ({id})\n\
		 StartLimitIntervalSec=0\n\
		 [Service]\n\
		 Type=exec\n\
		 Environment={}\n\
		 ExecStart=:{} apps rooms bot serve --{LOGIN_FLAG} --dir {}\n\
		 Restart=on-failure\n\
		 RestartPreventExitStatus={TERMINAL_EXIT}\n\
		 RestartSec=30s\n\
		 KillMode=mixed\n\
		 [Install]\n\
		 WantedBy=default.target\n",
		quoted(&format!("PATH={path}")),
		quoted(launcher),
		quoted(bot),
	);
	Ok(STAMP.seal(id, &body))
}

pub(super) fn owned(id: &str, bytes: &[u8]) -> bool {
	STAMP.recognizes(id, bytes)
}
