//! Reconcile explicitly selected deployment state through the same workspace
//! capabilities as an attached page. Never edit a session's files.
mod capabilities;
mod controller;
mod creation;
mod execution;
mod host;
mod inputs;
mod intent;
mod members;
mod pass;
mod profile;
mod report;
mod rooms;
mod transport;
use glowcap::{CaptpVersion, ConnectOptions, PendingWork, Runtime, RuntimeConfig, iroh};
use host::{attach, docker, find};
use intent::{Baseline, Room};
use report::{Phase, Run};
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

type Result<T> = std::result::Result<T, Box<dyn std::error::Error>>;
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
fn room<'a>(intent: &'a Intent, name: &str) -> Result<Option<&'a workspace::Room>> {
	let directory = &home(intent)?.id;
	let mut rows = intent.conversations.as_slice().iter().filter_map(|c| match c {
		Conversation::Room(r) if &r.directory == directory && r.name.text().as_str() == Some(name) => Some(r.as_ref()),
		_ => None,
	});
	let first = rows.next();
	if rows.next().is_some() {
		return Err("ambiguous room on home directory".into());
	}
	Ok(first)
}
struct Deployment<'a> {
	root: &'a Path,
	source: &'a Path,
	cfg: &'a Baseline,
	inputs: &'a inputs::Inputs,
	rt: &'a Runtime,
}
impl Deployment<'_> {
	async fn owner(&self, phase: Phase, report: &mut Run<'_>) -> Result<Option<Space>> {
		let name = &self.cfg.owner;
		let session = find(self.root, "session").await?.ok_or("shared session is down")?;
		let dir = find(self.root, "directory").await?.ok_or("directory is down")?;
		let w = attach(self.rt, &session).await?;
		let snap = w.snapshot().await?;
		if !snap.intent.directories.is_empty() {
			let expected = docker(&["exec", &dir, "/runtime/bin/glowcap", "apps", "rooms", "locator"]).await?;
			let current = rooms_glowcap::routes::Address::directory(&expected)?.ok_or("invalid directory locator")?;
			if directory(&w).await? != current.authority {
				return Err(
					"shared session belongs to a different directory. Restore its original directory before applying"
						.into(),
				);
			}
		}
		let apply = phase == Phase::Apply;
		if snap.intent.directories.is_empty() {
			report.change(phase, "owner", "register shared session with this exact name");
			if !apply {
				if self.cfg.operations {
					report.change(phase, "owner", "grant directory operations after registration");
				}
				return Ok(None);
			}
			let join = [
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
			];
			docker(&join).await.map_err(|_| registration_failure(name))?;
		} else {
			let d = home(&snap.intent)?;
			if d.nick.text().as_str() != Some(name) {
				report.change(phase, "owner", "rename the shared session");
				if apply {
					rooms::send(
						&w,
						snap.revision,
						"chooseDirectoryNickname",
						&[d.id.text().as_str().ok_or("home")?.into(), name.clone(), "exact".into()],
					)
					.await?
					.release()
					.await?;
				}
			}
		}
		if apply || home(&snap.intent)?.nick.text().as_str() == Some(name) {
			registered(&w, name).await?;
		}
		if self.cfg.operations {
			let (missing, local) = capabilities::operations(self.rt, &w, &dir, apply).await?;
			if local {
				report.event(
					phase,
					"owner",
					"local",
					"Trace is available on the host with deployment trace",
				);
			}
			for id in missing {
				report.change(phase, "owner", &format!("grant {id}"));
			}
		}
		report.event(phase, "owner", "ready", "registered");
		Ok(Some(w))
	}
	async fn member(
		&self,
		name: &str,
		shared: Option<&Space>,
		targets: &[(&Room, Option<rooms::Target>)],
		apply: bool,
		changes: &mut Vec<String>,
	) -> Result<()> {
		let restart = members::prepare(self, name, apply, changes).await?;
		let path = self.root.join("bots").join(name);
		let id = find(&path, "member-session").await?;
		let bot = if let Some(id) = id {
			let bot = bounded(attach(self.rt, &id)).await?;
			registered(&bot, name).await?;
			if let Some(owner) = shared
				&& directory(&bot).await? != directory(owner).await?
			{
				return Err("member belongs to a different home directory".into());
			}
			Some(bot)
		} else if apply {
			return Err("member session did not start".into());
		} else {
			None
		};
		for (room, target) in targets {
			if !room.members.includes(name) {
				continue;
			}
			if let (Some(bot), Some(target)) = (&bot, target) {
				if !bounded(rooms::join(self.rt, bot, &room.name, target, apply)).await? {
					continue;
				}
			} else if apply {
				return Err("room unavailable".into());
			}
			changes.push(format!("grant membership in #{}", room.name));
		}
		if restart {
			members::start(self.root, name).await?;
		}
		if self.cfg.operate_bots {
			let changed = match (shared, find(&path, "bot").await?) {
				(Some(w), Some(container)) => bounded(capabilities::bot(self.rt, w, &container, apply)).await?,
				_ if apply => return Err("bot is unavailable".into()),
				_ => true,
			};
			if changed {
				changes.push(format!("give {} control of every {} turn", self.cfg.owner, name));
			}
		}
		Ok(())
	}
}
async fn directory(w: &Space) -> Result<String> {
	Ok(home(&w.snapshot().await?.intent)?
		.id
		.text()
		.as_str()
		.ok_or("missing directory identity")?
		.into())
}
fn registration_failure(name: &str) -> String {
	format!("Registration of {name} is unconfirmed. Check the connection and Operator → Nicknames for a prior holder")
}

async fn registered(w: &Space, name: &str) -> Result<()> {
	let snap = w.snapshot().await?;
	if home(&snap.intent)?
		.assigned_nick
		.as_ref()
		.and_then(|n| n.text().as_str())
		!= Some(name)
	{
		return Err(registration_failure(name).into());
	}
	Ok(())
}
async fn bounded<T>(work: impl Future<Output = Result<T>>) -> Result<T> {
	tokio::time::timeout(Duration::from_secs(90), work)
		.await
		.map_err(|_| "No confirmation within 90 seconds")?
}
#[derive(Deserialize, serde::Serialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Plan {
	pub apply: bool,
	pub maintenance: Option<PathBuf>,
	pub source: Option<PathBuf>,
	pub node: Option<String>,
}
pub(crate) enum CommandLine<'a> {
	Watch { maintenance: Option<&'a Path> },
	Status,
	Request(&'a str),
	Plan { plan: Plan, json: bool },
}
impl CommandLine<'_> {
	pub fn json(&self) -> bool {
		!matches!(self, Self::Plan { json: false, .. })
	}
}

pub(crate) async fn run(root: &Path, command: CommandLine<'_>) -> Result<Value> {
	match command {
		CommandLine::Status => transport::control(root, None),
		CommandLine::Request(input) => transport::control(root, Some(input)),
		CommandLine::Watch { maintenance } => controller::run(root, maintenance, None).await,
		CommandLine::Plan { plan, json } => {
			let result = controller::run(root, None, Some(plan)).await?;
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
	plan: &Plan,
	publish: &mut controller::Controller,
) -> Result<Value> {
	let source = plan.source.as_deref().unwrap_or(root);
	let node = plan.node.as_deref();
	let apply = plan.apply;
	let mut report = Run::new(publish);
	let result: Result<()> = async {
		if let (Some(requested), Some(held)) = (&plan.maintenance, maintenance)
			&& requested != held
		{
			return Err("maintenance lock differs from the running controller".into());
		}
		let _maintenance = maintenance
			.or(plan.maintenance.as_deref())
			.map(|p| -> Result<_> {
				let file = std::fs::File::open(p)?;
				file.try_lock().map_err(|_| "Host maintenance in progress")?;
				Ok(file)
			})
			.transpose()?;
		let lock = std::fs::File::open(root)?;
		lock.try_lock().map_err(|_| "another configuration is in progress")?;
		let cfg = intent::load(source)?;
		let inputs = report.target(source, &cfg)?;
		let cfg = intent::select(cfg, node)?;
		let provider = iroh::provider(rooms_platform::serving::iroh_config(iroh::Reachability::Discovery));
		let host = glowcap::Host::with_options(rooms_glowcap::host_options())?;
		let rt = Runtime::open(RuntimeConfig::providers([provider]).adopt_host(&host)).await?;
		let deployment = Deployment {
			root,
			source,
			cfg: &cfg,
			inputs: &inputs,
			rt: &rt,
		};
		deployment.pass(Phase::Plan, &mut report).await;
		if let Some(node) = node
			&& !report.reviewed(node)
		{
			report.failed = true;
			report.event(
				Phase::Apply,
				node,
				"blocked",
				"Plan changed or prerequisites need repair. Check the shared session and rooms first.",
			);
		}
		if apply
			&& !report.failed
			&& let Err(error) = report.controller.begin(plan)
		{
			report.fail(
				Phase::Plan,
				"deployment",
				error.as_ref(),
				"Check the active repair before retrying.",
			);
		}
		if apply && report.failed {
			report.event(
				Phase::Apply,
				"deployment",
				"skipped",
				"preflight failed. Nothing changed.",
			);
		} else if apply && report.dirty {
			deployment.pass(Phase::Apply, &mut report).await;
			report.boundary(None);
			deployment.pass(Phase::Verify, &mut report).await;
		}
		rt.close(PendingWork::Cancel).await?;
		Ok(())
	}
	.await;
	if let Err(e) = result {
		report.fail(
			Phase::Plan,
			"deployment",
			e.as_ref(),
			"Check the configuration and deployment directory.",
		);
	}
	report.finish(apply)
}
