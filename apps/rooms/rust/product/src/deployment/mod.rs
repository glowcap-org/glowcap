//! A saved baseline names what to restore. Omitted state survives an apply.
//! Only a host-confirmed reset may discard the deployment.
//!
//! The controller serializes requests. Each run selects resources, observes
//! them and checks the caller's authority before passing an immutable plan
//! to live Rooms. Reports expose progress without the private action identities.
mod actions;
mod admission;
mod checkout;
mod controller;
mod fault;
mod host;
mod inputs;
mod intent;
mod live;
mod profile;
pub(crate) mod registration;
mod report;
mod reset;
mod resources;
mod run;
mod transport;
use actions::{Change, Observation};
use intent::{Baseline, Room};
use resources::{Scope, Step};
use serde::Deserialize;
use serde_json::{Value, json};
use std::collections::BTreeSet;
use std::path::{Path, PathBuf};
use std::time::Duration;

use fault::Fault;
type Result<T> = std::result::Result<T, Fault>;

fn operation() -> Result<String> {
	rooms_platform::entropy::identifier().map_err(|_| "entropy unavailable".into())
}

#[derive(Deserialize, serde::Serialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct HostRequest {
	pub maintenance: Option<PathBuf>,
	pub action: HostAction,
}
#[derive(Deserialize, serde::Serialize)]
#[serde(deny_unknown_fields)]
pub(crate) enum HostAction {
	Plan { apply: bool, node: Option<String> },
	Reset { confirm: Option<String> },
	Register(Box<registration::Registration>),
}
impl HostAction {
	fn mutates(&self) -> bool {
		match self {
			Self::Register(_) => true,
			Self::Plan { apply, .. } => *apply,
			Self::Reset { confirm } => confirm.is_some(),
		}
	}
}
pub(crate) enum CommandLine<'a> {
	Watch { maintenance: Option<&'a Path> },
	Status,
	Admit(&'a str),
	Request(&'a str),
	Host { request: HostRequest, json: bool },
}
impl CommandLine<'_> {
	pub fn json(&self) -> bool {
		!matches!(self, Self::Host { json: false, .. })
	}
}

pub(crate) async fn run(root: &Path, command: CommandLine<'_>) -> Result<Value> {
	match command {
		CommandLine::Admit(bot) => admission::request(root, bot),
		CommandLine::Status => transport::control(root, None),
		CommandLine::Request(input) => transport::control(root, Some(input)),
		CommandLine::Watch { maintenance } => controller::run(root, maintenance, None).await,
		CommandLine::Host { request, json } => {
			let result = controller::run(root, None, Some(request)).await?;
			if !json {
				report::print(&result);
			}
			Ok(result)
		}
	}
}

fn lock(root: &Path, maintenance: Option<&Path>) -> Result<(Option<std::fs::File>, std::fs::File)> {
	let guard = maintenance
		.map(|p| -> Result<_> {
			let file = std::fs::File::open(p)?;
			file.try_lock().map_err(|_| "Host maintenance in progress")?;
			Ok(file)
		})
		.transpose()?;
	let lock = std::fs::File::open(root)?;
	lock.try_lock().map_err(|_| "another configuration is in progress")?;
	Ok((guard, lock))
}
