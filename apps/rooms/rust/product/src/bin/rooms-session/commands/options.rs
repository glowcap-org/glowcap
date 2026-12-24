//! Typed handoff from the Zig command parser. Validate operation prerequisites
//! before opening a workspace. Argv syntax and discovery stay in the CLI.
use super::Failure;
use rooms_application::server::operations::listeners;
use serde::{Deserialize, Serialize};
use std::{collections::BTreeMap, path::PathBuf};
#[derive(Clone, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct Options {
	pub verb: String,
	pub state: PathBuf,
	pub named: BTreeMap<String, Vec<String>>,
	pub arguments: Vec<String>,
}
impl Options {
	pub fn get(&self, key: &str) -> Option<&str> {
		self.named.get(key)?.first().map(String::as_str)
	}
	pub fn values(&self, key: &str) -> Vec<String> {
		self.named.get(key).cloned().unwrap_or_default()
	}
	/// Every `--id` as an event number. `read` has already refused a verb whose
	/// ids are not numbers, so a command of such a verb reads them here.
	pub fn event_ids(&self) -> Result<Vec<u64>, Failure> {
		self.values("id")
			.iter()
			.map(|id| {
				id.parse()
					.map_err(|_| Failure::invalid("--id needs an unsigned integer"))
			})
			.collect()
	}
	pub fn number(&self, key: &str, default: u64) -> Result<u64, Failure> {
		self.get(key)
			.map(|v| {
				v.parse()
					.map_err(|_| Failure::invalid(format!("--{key} needs an unsigned integer")))
			})
			.unwrap_or(Ok(default))
	}
	pub fn read(body: &str) -> Result<Self, Failure> {
		if body.len() > 1024 * 1024 {
			return Err(Failure::exhausted("Rooms command exceeds 1 MiB"));
		}
		let mut options: Self = serde_json::from_str(body)?;
		if options.verb == "deployment-validate" {
			return Ok(options);
		}
		if options.state.as_os_str().is_empty() {
			return Err(Failure::invalid("--dir is required"));
		}
		options.state = std::path::absolute(&options.state)?;
		if options.number("wait", 30)? > 30 {
			return Err(Failure::invalid("--wait must be 0..30"));
		}
		// An event's id is a number. An access's id is the text its list shows.
		if !options.verb.starts_with("access-") {
			options.event_ids()?;
		}
		if matches!(options.verb.as_str(), "reply" | "leave") {
			let count = ["id", "room", "dm", "conversation"]
				.iter()
				.filter(|k| options.get(k).is_some())
				.count();
			if count != 1 {
				return Err(Failure::invalid("choose exactly one reply or leave target"));
			}
		}
		for required in match options.verb.as_str() {
			"reply" => &["text"][..],
			"dismiss" => &["id"][..],
			"resume" => &["accept-gap"][..],
			"recover" => &["acquisition"][..],
			_ => &[],
		} {
			if options.get(required).is_none() {
				return Err(Failure::invalid(format!("--{required} is required")));
			}
		}
		if options.verb == "join" && options.get("room").is_none() && options.get("nick").is_none() {
			return Err(Failure::invalid("join needs --room or --nick"));
		}
		if options.get("home-locator").is_some() && options.get("locator").is_some() {
			return Err(Failure::invalid("choose --locator or --home-locator"));
		}
		if options.verb == "command" && options.arguments.is_empty() {
			return Err(Failure::invalid("command needs an application command name"));
		}
		if options.get("operation").is_some() && options.get("base").is_none() {
			return Err(Failure::invalid(
				"--operation requires its original --base revision for exact replay",
			));
		}
		options.number("base", 0)?;
		if let Some(id) = options.get("acquisition") {
			super::acquisition::validate_id(id)?;
		}
		if options.get("exact-nick") == Some("true") && options.get("nick").is_none() {
			return Err(Failure::invalid("--exact-nick requires --nick"));
		}
		if options.get("existing-room") == Some("true") && options.get("room").is_none() {
			return Err(Failure::invalid("--existing-room requires --room"));
		}
		if let Some(nick) = options.get("nick")
			&& let Some(reason) = rooms_application::room::inbox::nick_refusal(nick)
		{
			return Err(Failure::invalid(reason));
		}
		if let Some(transport) = options.get("transport")
			&& listeners::Transport::parse(transport).is_none()
		{
			return Err(Failure::invalid(format!(
				"transport must be one of {}",
				listeners::TRANSPORTS.map(listeners::Transport::name).join(", ")
			)));
		}
		if let Some(reachability) = options.get("reachability")
			&& !["discovery", "direct"].contains(&reachability)
		{
			return Err(Failure::invalid("reachability must be discovery or direct"));
		}
		Ok(options)
	}

	pub(super) fn deployment(&self) -> Result<crate::deployment::CommandLine<'_>, Failure> {
		use crate::deployment::{CommandLine, HostAction, HostRequest, Registration};
		let maintenance = self.get("maintenance-lock").map(std::path::Path::new);
		let json = self.get("json").is_some();
		let mut modes = [
			"watch", "status", "request", "admit", "register", "reset", "adopt", "unmanage", "remove", "release",
		]
		.into_iter()
		.filter_map(|key| self.get(key).map(|value| (key, value)));
		let mode = modes.next();
		if modes.next().is_some() || mode.is_some() && (self.get("node").is_some() || self.get("apply").is_some()) {
			return Err(Failure::invalid(
				"choose one of --watch, --status, --request, --admit, --register, --adopt, --unmanage, --release, --remove, --reset or a plan",
			));
		}
		if self.get("confirm").is_some()
			&& !matches!(mode, Some(("reset" | "adopt" | "unmanage" | "release" | "remove", _)))
			&& !(mode.is_none() && self.get("apply") == Some("true"))
		{
			return Err(Failure::invalid(
				"--confirm requires --apply, --reset, --adopt, --unmanage, --release or --remove",
			));
		}
		let expected = self.get("if-current");
		if expected.is_some() && !matches!(mode, None | Some(("register", _))) {
			return Err(Failure::invalid("--if-current requires --register, a plan or --apply"));
		}
		let action = match mode {
			Some(("watch", _)) if json => return Err(Failure::invalid("--watch publishes its own reports")),
			Some(("watch", _)) => return Ok(CommandLine::Watch { maintenance }),
			Some(("admit", bot)) => return Ok(CommandLine::Admit(bot)),
			Some(("status", _)) => return Ok(CommandLine::Status),
			Some(("request", request)) => return Ok(CommandLine::Request(request)),
			Some((mode @ ("adopt" | "unmanage"), name)) => HostAction::Management {
				adopt: mode == "adopt",
				name: name.to_owned(),
				confirm: self.get("confirm").map(str::to_owned),
			},
			Some((mode @ ("remove" | "release"), name)) => HostAction::Remove {
				release: mode == "release",
				name: name.to_owned(),
				confirm: self.get("confirm").map(str::to_owned),
			},
			Some(("reset", _)) => HostAction::Reset {
				confirm: self.get("confirm").map(str::to_owned),
			},
			Some(("register", path)) => {
				let expected =
					expected.ok_or_else(|| Failure::invalid("--register requires --if-current GENERATION"))?;
				HostAction::Register(Box::new(
					Registration::read(std::path::Path::new(path), expected)
						.map_err(|e| Failure::invalid(e.to_string()))?,
				))
			}
			None => HostAction::Plan {
				confirm: self.get("confirm").map(str::to_owned),
				expected: expected.map(str::to_owned),
				detail: json,
				apply: self.get("apply") == Some("true"),
				node: self.get("node").map(str::to_owned),
			},
			_ => return Err(Failure::invalid("unknown deployment command")),
		};
		let maintenance = maintenance
			.map(std::path::absolute)
			.transpose()
			.map_err(|_| Failure::invalid("invalid maintenance path"))?;
		Ok(CommandLine::Host(HostRequest { maintenance, action }))
	}
}
