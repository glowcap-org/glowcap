//! The user's LaunchAgent loads at graphical login.
use super::{Error, ownership::Stamp, shell};
use crate::bot::serve::LOGIN_FLAG;
use std::{
	ffi::OsStr,
	path::{Path, PathBuf},
};

pub(super) fn directory(home: Option<&OsStr>) -> Result<PathBuf, Error> {
	let home = home
		.map(Path::new)
		.filter(|path| path.is_absolute())
		.ok_or_else(|| Error::Usage("HOME needs to name an absolute directory for the login service".into()))?;
	Ok(home.join("Library/LaunchAgents"))
}

pub(super) fn start(file: &str) -> String {
	format!("launchctl bootstrap gui/$(id -u) {}", shell(file))
}

pub(super) fn stop(id: &str) -> String {
	format!("launchctl bootout gui/$(id -u)/{}", shell(id))
}

pub(super) fn status(id: &str) -> String {
	format!("launchctl print gui/$(id -u)/{}", shell(id))
}

fn xml(value: &str) -> String {
	value.replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;")
}

const STAMP: Stamp = Stamp::new(
	"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<!-- glowcap Rooms bot login service v1 ",
	" -->",
);

pub(super) fn render(id: &str, launcher: &str, bot: &str, path: &str) -> String {
	let launcher_xml = xml(launcher);
	let path_xml = xml(path);
	let body = format!(
		"<plist version=\"1.0\">\n\
		 <dict>\n\
		 <key>Label</key><string>{}</string>\n\
		 <key>ProgramArguments</key>\n\
		 <array>\n\
		 <string>{launcher_xml}</string>\n\
		 <string>apps</string>\n\
		 <string>rooms</string>\n\
		 <string>bot</string>\n\
		 <string>serve</string>\n\
		 <string>--{LOGIN_FLAG}</string>\n\
		 <string>--dir</string>\n\
		 <string>{}</string>\n\
		 </array>\n\
		 <key>EnvironmentVariables</key><dict>\n\
		 <key>PATH</key><string>{path_xml}</string>\n\
		 </dict>\n\
		 <key>RunAtLoad</key><true/>\n\
		 <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>\n\
		 <key>ThrottleInterval</key><integer>30</integer>\n\
		 </dict>\n\
		 </plist>\n",
		xml(id),
		xml(bot),
	);
	STAMP.seal(id, &body)
}

pub(super) fn owned(id: &str, bytes: &[u8]) -> bool {
	STAMP.recognizes(id, bytes)
}

#[cfg(test)]
mod tests {
	use super::*;

	#[test]
	fn exact_ownership_survives_xml_metacharacters() {
		let bot = "/Bots/茶 & <tea>";
		let job = render("bot-id", "/My <apps>/glowcap", bot, "/A &amp; B:/C>'\"$%");
		assert!(job.contains("<string>/Bots/茶 &amp; &lt;tea&gt;</string>"));
		assert!(job.contains("<key>PATH</key><string>/A &amp;amp; B:/C&gt;'\"$%</string>"));
		assert!(owned("bot-id", job.as_bytes()));
		assert!(!owned("other", job.as_bytes()));
		for (old, new) in [
			("glowcap</string>", "other</string>"),
			("/A &amp;", "/B &amp;"),
			("30", "60"),
		] {
			assert!(!owned("bot-id", job.replace(old, new).as_bytes()));
		}
	}
}
