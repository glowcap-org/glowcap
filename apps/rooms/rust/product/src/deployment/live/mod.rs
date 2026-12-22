//! Live Rooms resources. Only this module holds attached workspace handles.
mod capabilities;
mod creation;
mod members;
mod observation;
mod resource;
mod rooms;
use super::baseline::{Baseline, Room, profile, schedule};
use super::{Fault, Result, host, operation};
use glowcap::{CaptpVersion, ConnectOptions, Runtime};
use host::{Processes, docker, inputs};
pub(super) use observation::{Change, Management, Observation};
pub(super) use resource::{Batch, Handles};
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
use std::{collections::BTreeSet, path::Path, time::Duration};

type Space = Workspace<HostPlatform>;

async fn attach(rt: &Runtime, container: &str) -> Result<Space> {
	let link = docker(&[
		"exec",
		container,
		"/runtime/bin/glowcap",
		"apps",
		"rooms",
		"session",
		"ready",
		"--file=/run/rooms-session/use.sturdyref",
	])
	.await?;
	let parsed = glowcap::parse_sturdyref(&link, CaptpVersion::V1_0)?;
	let connection = rt.connect(&parsed.locator, ConnectOptions::default()).await?;
	let reference = connection.fetch(std::str::from_utf8(&parsed.swissnum)?).await?;
	Ok(Workspace::new(Client::new(connection, HostPlatform), reference))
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
pub(super) struct Deployment<'a> {
	pub root: &'a Path,
	pub cfg: &'a Baseline,
	pub inputs: &'a inputs::Inputs,
	pub rt: &'a Runtime,
}
struct Shared {
	space: Space,
	authority: String,
	joined: bool,
}
impl Deployment<'_> {
	async fn owner(&self, processes: &Processes) -> Result<(Shared, Observation)> {
		let name = &self.cfg.owner;
		let session = processes
			.find(self.root, "session")
			.await?
			.ok_or("shared session is down")?;
		let dir = processes
			.find(self.root, "directory")
			.await?
			.ok_or("directory is down")?;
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
		let processes = Processes::default();
		let session = processes
			.find(self.root, "session")
			.await?
			.ok_or("shared session is down")?;
		let dir = processes
			.find(self.root, "directory")
			.await?
			.ok_or("directory is down")?;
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
