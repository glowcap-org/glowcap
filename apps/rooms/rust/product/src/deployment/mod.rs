//! A saved baseline names what to restore. Omitted state survives an apply.
//! Only a host-confirmed reset may discard the deployment.
//!
//! The controller serializes requests. Each run selects resources, observes
//! them and checks the caller's authority before passing an immutable plan
//! to live Rooms. Reports expose progress without the private action identities.
mod baseline;
mod controller;
mod fault;
mod host;
mod live;

pub(crate) use controller::run;
pub(crate) use host::Registration;
use serde::Deserialize;
use std::path::{Path, PathBuf};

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
	Register(Box<Registration>),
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
