//! Reconcile explicitly selected deployment state through the same workspace
//! capabilities as an attached page. Never edit a session's files.
mod actions;
mod admission;
mod capabilities;
mod controller;
mod creation;
mod fault;
mod host;
mod inputs;
mod intent;
mod members;
mod pass;
mod profile;
pub(crate) mod registration;
mod registry;
mod report;
mod reset;
mod resources;
mod rooms;
mod transport;
use actions::{Change, Observation};
use glowcap::{CaptpVersion, ConnectOptions, PendingWork, Runtime, RuntimeConfig, iroh};
use host::{attach, docker, find};
use intent::{Baseline, Room};
use report::Run;
use rooms_application::{
	content::session::{
		custody::{Coordinate, FieldKey, Role},
		workspace::{self, Conversation, Intent},
	},
	room::policy::RoomPolicy,
};
use rooms_glowcap::client::workspace::{Command, EffectStatus, Import, ResultImport};
use rooms_glowcap::client::{Client, workspace::Workspace};
use rooms_platform::HostPlatform;
use serde::Deserialize;
use serde_json::{Value, json};
use std::collections::BTreeSet;
use std::path::{Path, PathBuf};
use std::time::Duration;

use fault::Fault;
type Result<T> = std::result::Result<T, Fault>;
type Space = Workspace<HostPlatform>;

fn operation() -> Result<String> {
	rooms_platform::entropy::identifier().map_err(|_| "entropy unavailable".into())
}

fn home(intent: &Intent) -> Result<&workspace::Directory> {
	let mut homes = intent.directories.as_slice().iter().filter(|d| d.home);
	homes
		.next()
		.filter(|_| homes.next().is_none())
		.ok_or("expected one home directory".into())
}
fn key<T>() -> Result<FieldKey<T>> {
	Ok(serde_json::from_value(json!(operation()?))?)
}
fn home_rooms(intent: &Intent) -> Result<impl Iterator<Item = &workspace::Room>> {
	let directory = &home(intent)?.id;
	Ok(intent.conversations.as_slice().iter().filter_map(move |c| match c {
		Conversation::Room(r) if &r.directory == directory => Some(r.as_ref()),
		_ => None,
	}))
}
fn room<'a>(intent: &'a Intent, name: &str) -> Result<Option<&'a workspace::Room>> {
	let mut rows = home_rooms(intent)?.filter(|r| r.name.text().as_str() == Some(name));
	let first = rows.next();
	if rows.next().is_some() {
		return Err("ambiguous room on home directory".into());
	}
	Ok(first)
}
struct Deployment<'a> {
	root: &'a Path,
	cfg: &'a Baseline,
	inputs: &'a inputs::Inputs,
	rt: &'a Runtime,
}
struct Shared {
	space: Space,
	authority: String,
	joined: bool,
}
impl Deployment<'_> {
	async fn owner(&self) -> Result<(Shared, Observation)> {
		let name = &self.cfg.owner;
		let session = find(self.root, "session").await?.ok_or("shared session is down")?;
		let dir = find(self.root, "directory").await?.ok_or("directory is down")?;
		let w = attach(self.rt, &session).await?;
		let snap = w.snapshot().await?;
		let expected = docker(&["exec", &dir, "/runtime/bin/glowcap", "apps", "rooms", "locator"]).await?;
		let current = rooms_glowcap::routes::Address::directory(&expected)?.ok_or("invalid directory locator")?;
		let mut changes = vec![];
		let joined = !snap.intent.directories.is_empty();
		if !joined {
			changes.push(Change::Register(name.clone()));
		} else if let Some(from) = nickname_change(&snap.intent, &current.authority, name)? {
			changes.push(Change::RenameOwner { from, to: name.clone() });
		}
		if self.cfg.operations {
			changes.extend(capabilities::operations(self.rt, &w, &snap.intent, &dir, None).await?)
		}
		let obs = Observation::new(Some(format!("{session}:{dir}:{}", current.authority)), changes);
		Ok((
			Shared {
				space: w,
				authority: current.authority,
				joined,
			},
			obs,
		))
	}
	async fn update_owner(&self, shared: &Shared, approved: &Observation) -> Result<()> {
		let name = &self.cfg.owner;
		let w = &shared.space;
		let session = find(self.root, "session").await?.ok_or("shared session is down")?;
		let dir = find(self.root, "directory").await?.ok_or("directory is down")?;
		if approved.identity.as_ref() != Some(&format!("{session}:{dir}:{}", shared.authority)) {
			return Err("deployment changed".into());
		}
		if approved.changes.contains(&Change::Register(name.clone())) {
			docker(&[
				"exec",
				&session,
				"/runtime/bin/glowcap",
				"apps",
				"rooms",
				"session",
				"join",
				"--dir=/session-state",
				"--home-locator=http://directory:8080/locator",
				&format!("--nick={name}"),
				"--exact-nick",
			])
			.await
			.map_err(|_| registration_failure(name))?;
		} else if let Some(Change::RenameOwner { from, to }) = approved
			.changes
			.iter()
			.find(|c| matches!(c, Change::RenameOwner { .. }))
		{
			rename(w, &shared.authority, from, to).await?;
		}
		let current = w.snapshot().await?;
		if nickname_change(&current.intent, &shared.authority, name)?.is_some() {
			return Err(registration_failure(name));
		}
		if self.cfg.operations {
			capabilities::operations(self.rt, w, &current.intent, &dir, Some(&approved.changes)).await?;
		}
		Ok(())
	}
}
fn checked_home<'a>(intent: &'a Intent, authority: &str) -> Result<&'a workspace::Directory> {
	let current = home(intent)?;
	if current.id.text().as_str() != Some(authority) {
		return Err("session belongs to a different home directory".into());
	}
	Ok(current)
}
fn nickname_change(intent: &Intent, authority: &str, target: &str) -> Result<Option<String>> {
	let current = checked_home(intent, authority)?;
	let nick = current.nick.text().as_str().ok_or("missing nickname")?;
	if nick != target {
		return Ok(Some(nick.to_owned()));
	}
	if current.assigned_nick.as_ref().and_then(|n| n.text().as_str()) != Some(target) {
		return Err(registration_failure(target));
	}
	Ok(None)
}
async fn rename(w: &Space, authority: &str, from: &str, to: &str) -> Result<()> {
	let snap = w.snapshot().await?;
	if checked_home(&snap.intent, authority)?.nick.text().as_str() != Some(from) {
		return Err("session nickname changed".into());
	}
	rooms::send(
		w,
		snap.revision,
		"chooseDirectoryNickname",
		&[authority.into(), to.into(), "exact".into()],
	)
	.await?
	.release()
	.await?;
	Ok(())
}
fn registration_failure(name: &str) -> Fault {
	Fault::Said(format!(
		"Registration of {name} is unconfirmed. Check the connection and Operator → Nicknames for a prior holder"
	))
}

async fn bounded<T>(work: impl Future<Output = Result<T>>) -> Result<T> {
	tokio::time::timeout(Duration::from_secs(90), work)
		.await
		.map_err(|_| "No confirmation within 90 seconds")?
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

async fn once(
	maintenance: Option<&Path>,
	root: &Path,
	controller: &controller::Controller,
	caller: controller::Caller<'_>,
) -> Result<(Value, controller::Offer)> {
	let mut report = Run::new(controller, caller)?;
	let mut erased = false;
	let mut rebuilding = false;
	let result: Result<Option<Value>> = async {
		let _locks = lock(root, maintenance)?;
		if !matches!(report.caller, controller::Caller::Reset(_)) && reset::pending(root).try_exists()? {
			return Err(reset::INTERRUPTED.into());
		}
		rebuilding = reset::rebuilding(root).try_exists()?;
		if rebuilding && matches!(report.caller, controller::Caller::Reset(_)) {
			return Err(reset::REBUILD.into());
		}
		let mut cfg = Baseline::saved(root)?.ok_or("missing baseline.json")?;
		use controller::Caller;
		let node = match report.caller {
			Caller::Admission { grant, seat } => {
				grant.register(root, &mut cfg, seat)?;
				Some(seat)
			}
			Caller::Operator { node, .. } => Some(node),
			Caller::Host { node, .. } => node,
			Caller::Observe | Caller::Reset(_) => None,
		};
		let resources::Graph { layers, dependencies } = cfg.register(node)?;
		let mut inputs = report.target(root, &cfg, dependencies)?;
		if let controller::Caller::Reset(confirm) = report.caller {
			let inventory = reset::Inventory::read(root, &cfg, &mut inputs).await?;
			if let Some(digest) = confirm {
				let image = inventory.teardown(root, digest).await?;
				// The old data is gone even if starting the replacement fails.
				erased = true;
				rebuilding = true;
				host::cli(root, &["up"], &["--image", &image]).await?;
			} else {
				return Ok(Some(inventory.preview(&cfg)?));
			}
		}
		let provider = iroh::provider(rooms_platform::serving::iroh_config(iroh::Reachability::Discovery));
		let host = glowcap::Host::with_options(rooms_glowcap::host_options())?;
		let rt = Runtime::open(RuntimeConfig::providers([provider]).adopt_host(&host)).await?;
		let deployment = Deployment {
			root,
			cfg: &cfg,
			inputs: &inputs,
			rt: &rt,
		};
		deployment.reconcile(&layers, &mut report).await;
		rt.close(PendingWork::Cancel).await?;
		if rebuilding
			&& matches!(
				report.caller,
				Caller::Reset(Some(_))
					| Caller::Host {
						apply: true,
						node: None
					}
			)
			&& report.converged()
		{
			reset::finish_rebuild(root)?;
			rebuilding = false;
		}
		Ok(None)
	}
	.await;
	if let Ok(Some(preview)) = result {
		return Ok((preview, controller::Offer::default()));
	}
	if let Err(e) = result {
		report.fail(
			false,
			"deployment",
			&e,
			"Check the configuration and deployment directory.",
		);
	}
	let (mut result, offer) = report.finish(root)?;
	if erased || rebuilding {
		result["reset"] = json!(true);
		result["rebuilding"] = json!(rebuilding);
		result["summary"] = json!(if rebuilding {
			reset::REBUILD
		} else {
			"Rooms data was reset and the configuration verified."
		});
	}
	Ok((result, offer))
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

#[test]
fn a_rename_requires_the_expected_directory_even_when_the_nickname_differs() -> Result<()> {
	let mut intent = Intent::empty();
	let row = serde_json::from_value(json!({
		"id":"here","access":operation()?,"home":true,"nick":"old","nickAllocation":"exact"
	}))?;
	intent.directories.try_push(row).map_err(|_| "directory full")?;
	assert!(nickname_change(&intent, "elsewhere", "new").is_err());
	assert_eq!(nickname_change(&intent, "here", "new")?.as_deref(), Some("old"));
	assert!(nickname_change(&intent, "here", "old").is_err());
	Ok(())
}
