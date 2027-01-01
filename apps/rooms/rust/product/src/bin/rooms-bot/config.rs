//! The bot's settings. `serve` writes what its flags name over what the
//! bot directory stored, so a later `serve` with no flags reuses them.
use super::{
	error::Error,
	harness::{self, Extensions, Permission, Requested},
	home,
	link::Link,
	request::Request,
	store::{self, Store},
};
use rooms_application::live::Detail;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::path::{Path, PathBuf};

const FILE: &str = "config.json";
/// The `serve` flag that drops the stored instructions file.
pub const NO_INSTRUCTIONS: &str = "no-instructions";
pub const NO_WORKDIR: &str = "no-workdir";
pub const DEFAULT_DEADLINE_SECS: u64 = 600;
const MAX_DEADLINE_SECS: u64 = 24 * 60 * 60;
/// Messages in one conversation the bot answers in an hour, unless set.
pub const DEFAULT_CONVERSATION_LIMIT: u32 = 60;
/// The most messages an hour `--conversation-limit` can allow in one conversation.
const MAX_LIMIT: u32 = 100_000;

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum SessionScope {
	#[default]
	Conversation,
	Bot,
}

impl SessionScope {
	/// The name `--session-scope` takes.
	pub fn as_str(self) -> &'static str {
		match self {
			Self::Conversation => "conversation",
			Self::Bot => "bot",
		}
	}

	/// The scope `--session-scope` names, or none.
	fn parse(name: &str) -> Option<Self> {
		[Self::Conversation, Self::Bot]
			.into_iter()
			.find(|scope| scope.as_str() == name)
	}

	fn is_conversation(&self) -> bool {
		*self == Self::Conversation
	}
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Config {
	pub harness: String,
	pub model: Option<String>,
	#[serde(default, skip_serializing_if = "Option::is_none")]
	pub effort: Option<String>,
	pub permission: Permission,
	/// What the agent loads of what its operator installed in it.
	pub extensions: Extensions,
	/// What the transcript every reader of an agent line follows holds.
	pub watch_detail: Detail,
	pub deadline_secs: u64,
	/// The absolute path of the `glowcap` executable the harness is told to use.
	pub glowcap: PathBuf,
	pub conversation_limit: u32,
	/// The absolute path of a file whose text each turn adds to the agent's
	/// instructions.
	pub instructions: Option<PathBuf>,
	/// The operator's shared agent working directory, when configured.
	#[serde(default, skip_serializing_if = "Option::is_none")]
	pub workdir: Option<PathBuf>,
	#[serde(default, skip_serializing_if = "SessionScope::is_conversation")]
	pub session_scope: SessionScope,
}

/// A stored document: the settings, and every field beside them, which this
/// bot does not read. Serde's own refusal names only the first such field.
#[derive(Deserialize)]
struct Stored {
	#[serde(flatten)]
	config: Config,
	#[serde(flatten)]
	unread: std::collections::BTreeMap<String, Value>,
}

/// The settings a document stored by an earlier bot may lack, each with the
/// value `serve` stores when the operator names no choice.
const ADDED: [(&str, &str); 2] = [("watch_detail", "\"outline\""), ("extensions", "\"none\"")];

/// The flags `serve` reads that belong to the configuration.
pub const FLAGS: [&str; 12] = [
	"harness",
	"model",
	"effort",
	"permission",
	"extensions",
	"watch-detail",
	"deadline",
	"glowcap",
	"conversation-limit",
	"instructions",
	"workdir",
	"session-scope",
];

/// Every setting `serve` reads as a flag or as a variable: [`FLAGS`] and the
/// session link.
pub fn variable_flags() -> Vec<&'static str> {
	FLAGS.iter().copied().chain([super::link::FLAG]).collect()
}

/// The operator's instructions at `path`, checked on each read.
pub fn instructions(path: &Path) -> Result<String, Error> {
	let unreadable = |reason: String| Error::Config(format!("the instructions file {} {reason}", path.display()));
	rooms_product::bot_settings::instructions(path)
		.map_err(&unreadable)?
		.ok_or_else(|| unreadable("does not exist".into()))
}

/// `<prefix>/bin/glowcap`, found from this executable in `<prefix>/libexec`.
pub(super) fn installed_glowcap() -> Option<PathBuf> {
	let exe = std::env::current_exe().ok()?;
	let candidate = exe.parent()?.parent()?.join("bin").join("glowcap");
	candidate.is_file().then_some(candidate)
}

fn absolute(path: &Path) -> Result<PathBuf, Error> {
	std::path::absolute(path).map_err(Error::io("resolving the glowcap path"))
}

/// Refuse a path that is not an existing executable regular file, since the
/// harness is told to run it and a turn would only find out later.
fn executable(path: &Path) -> Result<(), Error> {
	if super::harness::runnable(path) {
		return Ok(());
	}
	Err(Error::Config(format!(
		"the glowcap path {} is not an existing executable file, so pass --glowcap with the path of the glowcap executable",
		path.display()
	)))
}

/// A whole number from 1 to `max`, or none.
fn ranged<N>(text: &str, max: N) -> Option<N>
where
	N: std::str::FromStr + PartialOrd + From<u8>,
{
	text.parse::<N>().ok().filter(|n| *n >= N::from(1) && *n <= max)
}

impl Config {
	pub fn load(store: &Store) -> Result<Option<Self>, Error> {
		store.read::<Value>(FILE)?.map(Self::decode).transpose()
	}

	/// The settings a stored document holds. A document that lacks a setting
	/// in [`ADDED`] or holds a field this bot does not read is refused with
	/// every line to add and every field to delete, so one edit settles all.
	fn decode(mut document: Value) -> Result<Self, Error> {
		let mut lacking: Vec<String> = Vec::new();
		if let Some(fields) = document.as_object_mut() {
			for (name, value) in ADDED {
				if !fields.contains_key(name) {
					lacking.push(format!("\"{name}\": {value}"));
					let value = serde_json::from_str(value).map_err(|error| Error::unreadable(FILE, error))?;
					fields.insert(name.to_owned(), value);
				}
			}
		}
		let Stored { config, unread } =
			serde_json::from_value(document).map_err(|error| Error::unreadable(FILE, error))?;
		if lacking.is_empty() && unread.is_empty() {
			return Ok(config);
		}
		let mut edits = Vec::new();
		if !lacking.is_empty() {
			edits.push(format!(
				"add {}, each the setting's default, which the bot guide names the other choices of",
				lacking.join(" and ")
			));
		}
		if !unread.is_empty() {
			let names: Vec<&str> = unread.keys().map(String::as_str).collect();
			edits.push(format!("delete {}, which this bot does not read", names.join(" and ")));
		}
		Err(Error::Config(format!(
			"{FILE} in the bot directory does not hold the settings this bot reads. In {FILE}, {}, then run serve again",
			edits.join(", and ")
		)))
	}

	pub fn save(&self, store: &Store) -> Result<(), Error> {
		store.write(FILE, self)
	}

	/// The settings of a bot directory that is configured, read without the
	/// lease so a command can run beside a `serve` that holds it. A directory
	/// is configured once `serve` has stored both its settings and its session
	/// link. One without the other is not, because a service started from it
	/// could not reach a session.
	pub fn configured(dir: &Path) -> Result<Option<Self>, Error> {
		let dir = super::store::directory(dir)?;
		if Link::load(&dir)?.is_none() {
			return Ok(None);
		}
		super::store::read_unleased::<Value>(&dir, FILE)?
			.map(Self::decode)
			.transpose()
	}

	/// Lay the request's flags over the stored configuration.
	pub fn resolve(stored: Option<Self>, request: &Request) -> Result<Self, Error> {
		let harness = match (request.single("harness")?, &stored) {
			(Some(name), _) => name.to_owned(),
			(None, Some(stored)) => stored.harness.clone(),
			(None, None) => return Err(Error::Config("--harness is required the first time".into())),
		};
		let permission = Self::permission(stored.as_ref(), request)?;
		let watch_detail = Self::detail(
			request,
			"watch-detail",
			stored.as_ref().map(|stored| stored.watch_detail),
		)?;
		let deadline_secs = match request.single("deadline")? {
			Some(text) => ranged(text, MAX_DEADLINE_SECS)
				.ok_or_else(|| Error::Config(format!("--deadline must be 1 to {MAX_DEADLINE_SECS} seconds")))?,
			None => stored
				.as_ref()
				.map_or(DEFAULT_DEADLINE_SECS, |stored| stored.deadline_secs),
		};
		let extensions = match request.single("extensions")? {
			Some(name) => {
				Extensions::parse(name).ok_or_else(|| Error::Config("--extensions must be none or installed".into()))?
			}
			None => stored
				.as_ref()
				.map_or_else(Extensions::default, |stored| stored.extensions),
		};
		let glowcap = Self::glowcap(stored.as_ref(), request)?;
		executable(&glowcap)?;
		let adapter = harness::lookup(&harness, &glowcap).map_err(|error| Error::Config(error.to_string()))?;
		let instructions_path = Self::instructions_path(stored.as_ref(), request)?;
		if let Some(path) = &instructions_path {
			instructions(path)?;
		}
		let session_scope = match request.single("session-scope")? {
			None => stored
				.as_ref()
				.map_or(SessionScope::default(), |config| config.session_scope),
			Some(name) => SessionScope::parse(name)
				.ok_or_else(|| Error::Usage("--session-scope must be conversation or bot".into()))?,
		};
		let kept = stored.as_ref().filter(|stored| stored.harness == harness);
		let model = Self::selection(request, "model", "no-model", kept.and_then(|c| c.model.as_deref()))?;
		let effort = Self::selection(request, "effort", "no-effort", kept.and_then(|c| c.effort.as_deref()))?;
		let asked = Requested {
			permission,
			extensions,
			shared_session: session_scope == SessionScope::Bot,
			model: model.as_deref(),
			effort: effort.as_deref(),
		};
		adapter
			.supports(asked, &home::path(&store::directory(&request.state)?))
			.map_err(|reason| {
				let model = model.as_ref().map(|model| format!(", --model {model}"));
				Error::Config(format!(
					"--harness {harness} cannot run with --permission {}, --extensions {}{} and --session-scope {}: \
					 {reason}",
					permission.as_str(),
					extensions.as_str(),
					model.unwrap_or_default(),
					session_scope.as_str()
				))
			})?;
		Ok(Self {
			harness,
			model,
			effort,
			permission,
			extensions,
			watch_detail,
			deadline_secs,
			glowcap,
			conversation_limit: match request.single("conversation-limit")? {
				Some(text) => ranged(text, MAX_LIMIT)
					.ok_or_else(|| Error::Config(format!("--conversation-limit must be 1 to {MAX_LIMIT}")))?,
				None => stored
					.as_ref()
					.map_or(DEFAULT_CONVERSATION_LIMIT, |stored| stored.conversation_limit),
			},
			instructions: instructions_path,
			workdir: Self::working_directory(stored.as_ref(), request)?,
			session_scope,
		})
	}

	pub fn shared_session(&self) -> bool {
		self.session_scope == SessionScope::Bot
	}

	pub fn agent_directory<'a>(&'a self, root: &Path, managed: &'a Path) -> std::borrow::Cow<'a, Path> {
		use std::borrow::Cow;
		match &self.workdir {
			Some(path) => Cow::Borrowed(path),
			// A live Pi or ACP process keeps the directory it opened in.
			None if self.shared_session() => Cow::Owned(root.join("agent-workspace")),
			None => Cow::Borrowed(managed),
		}
	}

	pub fn prepare_agent_directory<'a>(
		&'a self,
		root: &Path,
		managed: &'a Path,
	) -> Result<std::borrow::Cow<'a, Path>, Error> {
		let directory = self.agent_directory(root, managed);
		if let std::borrow::Cow::Owned(path) = &directory {
			std::fs::create_dir_all(path).map_err(Error::io("creating the bot's agent workspace"))?;
		}
		Ok(directory)
	}

	fn selection(request: &Request, key: &str, clear: &str, stored: Option<&str>) -> Result<Option<String>, Error> {
		let requested = request.single(key)?;
		if request.named.contains_key(clear) {
			if requested.is_some() && !request.came_from_environment(key) {
				return Err(Error::Usage(format!("--{key} and --{clear} cannot be given together")));
			}
			return Ok(None);
		}
		Ok(requested.or(stored).map(str::to_owned))
	}

	fn working_directory(stored: Option<&Self>, request: &Request) -> Result<Option<PathBuf>, Error> {
		let configured = match (request.single("workdir")?, request.named.contains_key(NO_WORKDIR)) {
			(Some(_), true) if !request.came_from_environment("workdir") => {
				return Err(Error::Usage(
					"--workdir and --no-workdir cannot be given together".into(),
				));
			}
			(_, true) => return Ok(None),
			(Some(path), false) => Some(Path::new(path)),
			(None, false) => stored.and_then(|settings| settings.workdir.as_deref()),
		};
		let Some(path) = configured else { return Ok(None) };
		let resolved = path.canonicalize().map_err(|error| {
			Error::Config(format!(
				"the working directory {} cannot be opened: {error}",
				path.display()
			))
		})?;
		if !resolved.is_dir() {
			return Err(Error::Config(format!(
				"the working directory {} is not a directory",
				resolved.display()
			)));
		}
		if resolved.to_str().is_none() {
			return Err(Error::Config(
				"choose a working directory whose resolved path is UTF-8".into(),
			));
		}
		let state = request
			.state
			.canonicalize()
			.map_err(Error::io("resolving the bot state directory"))?;
		if resolved.starts_with(&state) || state.starts_with(&resolved) {
			return Err(Error::Config(
				"choose a working directory separate from the bot state directory".into(),
			));
		}
		Ok(Some(resolved))
	}

	/// The detail the request's `flag` names, else the stored one, else outline.
	fn detail(request: &Request, flag: &str, stored: Option<Detail>) -> Result<Detail, Error> {
		match request.single(flag)? {
			Some(name) => Detail::named(name).ok_or_else(|| Error::Config(format!("--{flag} must be outline or full"))),
			None => Ok(stored.unwrap_or_default()),
		}
	}

	/// The permission the request names, else the stored one. Only the flag
	/// raises a stored `safe` to `full`, never the environment.
	fn permission(stored: Option<&Self>, request: &Request) -> Result<Permission, Error> {
		let permission = match request.single("permission")? {
			Some(name) => {
				Permission::parse(name).ok_or_else(|| Error::Config("--permission must be safe or full".into()))?
			}
			None => stored.map_or_else(Permission::default, |stored| stored.permission),
		};
		let raised = stored.is_some_and(|stored| permission.requires_flag(stored.permission));
		if raised && request.came_from_environment("permission") {
			return Err(Error::Config(
				"GLOWCAP_ROOMS_BOT_PERMISSION=full does not raise a bot stored as safe. To let this bot do anything you can, run serve once with --permission full"
					.into(),
			));
		}
		Ok(permission)
	}

	/// The glowcap executable the request names, else the stored one, else the
	/// installed one.
	fn glowcap(stored: Option<&Self>, request: &Request) -> Result<PathBuf, Error> {
		match request.single("glowcap")? {
			Some(path) => absolute(Path::new(path)),
			None => stored
				.map(|stored| stored.glowcap.clone())
				.or_else(installed_glowcap)
				.ok_or_else(|| Error::Config("pass --glowcap with the path of the glowcap executable".into())),
		}
	}

	/// The instructions file the request names, else the stored one, unless the
	/// request drops it.
	fn instructions_path(stored: Option<&Self>, request: &Request) -> Result<Option<PathBuf>, Error> {
		match (
			request.single("instructions")?,
			request.named.contains_key(NO_INSTRUCTIONS),
		) {
			(Some(_), true) if !request.came_from_environment("instructions") => Err(Error::Usage(format!(
				"--instructions and --{NO_INSTRUCTIONS} cannot be given together"
			))),
			(_, true) => Ok(None),
			(Some(path), false) => absolute(Path::new(path)).map(Some),
			(None, false) => Ok(stored.and_then(|stored| stored.instructions.clone())),
		}
	}
}

#[cfg(test)]
mod tests;
