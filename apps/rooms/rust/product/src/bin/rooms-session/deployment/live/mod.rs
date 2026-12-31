//! Live Rooms resources. Only this module holds attached workspace handles.
mod capabilities;
mod creation;
mod members;
pub(super) use members::idle;
mod observation;
mod release;
mod resource;
mod rooms;
mod seats;
pub(super) use release::{Departure, Outcome as ReleaseOutcome, release};

use super::baseline::{Baseline, Room, SHARED, profile, schedule};
use super::provider::*;
use super::{Fault, Result, host, operation};
use glowcap::{CaptpVersion, ConnectOptions, Runtime};
pub(super) use observation::{Change, Management, Observation};
pub(super) use resource::{Batch, Handles};
use rooms_application::content::session::{
	custody::{Coordinate, FieldKey, Role},
	workspace::{self, Conversation, Intent},
};
use rooms_glowcap::client::workspace::{Command, EffectStatus, Import, RecoveredEffect, ResultImport};
use rooms_glowcap::client::{Client, workspace::Workspace};
use rooms_platform::HostPlatform;
use serde::Deserialize;
use serde_json::{Value, json};
use std::{path::Path, time::Duration};

type Space = Workspace<HostPlatform>;

pub(super) async fn runtime(provider: &impl Connections) -> Result<(glowcap::Host, Runtime)> {
	let host = glowcap::Host::with_options(rooms_glowcap::host_options())?;
	let rt = Runtime::open(provider.transport().adopt_host(&host)).await?;
	Ok((host, rt))
}

async fn attach(rt: &Runtime, provider: &impl Connections, id: &SessionId) -> Result<Space> {
	let link = provider.workspace(id).await?;
	let parsed = glowcap::parse_sturdyref(&link, CaptpVersion::V1_0)?;
	let connection = rt.connect(&parsed.locator, ConnectOptions::default()).await?;
	let reference = connection.fetch(std::str::from_utf8(&parsed.swissnum)?).await?;
	Ok(Workspace::new(Client::new(connection, HostPlatform), reference))
}

// A retry follows the original observation. Only a command with no
// receipt may dispatch. A cold unknown has no executor to resume.
async fn settle(
	command: &Command<HostPlatform>,
	receipt: Option<RecoveredEffect<HostPlatform>>,
) -> Result<EffectStatus> {
	let status = if let Some(receipt) = receipt {
		if receipt.canonical() != command.canonical() {
			return Err("Session receipt differs from the saved request.".into());
		}
		match receipt.status().await? {
			EffectStatus::Unknown => receipt.resume().await?,
			status => status,
		}
	} else {
		command.submit().await?
	};
	Ok(if status == EffectStatus::Pending {
		command.receive().await?
	} else {
		status
	})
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
pub(super) struct Deployment<'a, P: Provider> {
	pub provider: &'a P,
	pub root: &'a Path,
	pub cfg: &'a Baseline,
	pub inputs: &'a P::Inputs,
	pub rt: &'a Runtime,
}
struct Shared {
	member: rooms::Member,
	directory: DirectoryId,
	authority: String,
	joined: bool,
}
impl<P: Provider> Deployment<'_, P> {
	async fn owner(&self) -> Result<(Shared, Observation)> {
		let name = &self.cfg.owner;
		let (session, dir) = self.provider.base(self.root).await?;
		let w = attach(self.rt, self.provider, &session).await?;
		let snap = w.snapshot().await?;
		let expected = self.provider.locator(&dir).await?;
		let current = rooms_glowcap::routes::Address::directory(&expected)?.ok_or("invalid directory locator")?;
		let joined = !snap.intent.directories.is_empty();
		let change = if joined {
			nickname_change(&snap.intent, &current.authority, name)?
				.map(|from| Change::RenameOwner { from, to: name.clone() })
		} else {
			Some(Change::Register(name.clone()))
		};
		let obs = Observation::new(
			Some(serde_json::to_string(&(&session, &dir, &current.authority))?),
			change,
		);
		Ok((
			Shared {
				member: rooms::Member::new(w, &snap.intent, joined && self.provider.cached())?,
				directory: dir,
				authority: current.authority,
				joined,
			},
			obs,
		))
	}
	async fn update_owner(&self, writer: &host::Writer<'_>, shared: &Shared, approved: &Observation) -> Result<()> {
		let name = &self.cfg.owner;
		let w = &shared.member.space;
		let (session, dir) = self.provider.base(self.root).await?;
		if approved.identity.as_ref() != Some(&serde_json::to_string(&(&session, &dir, &shared.authority))?) {
			return Err("deployment changed".into());
		}
		match approved.change() {
			Some(Change::Register(target)) if target == name => {
				self.provider
					.register(writer, &session, name)
					.await
					.map_err(|_| registration_failure(name))?;
			}
			Some(Change::RenameOwner { from, to }) if to == name => rename(w, &shared.authority, from, to).await?,
			_ => return Err("unexpected shared session change".into()),
		}
		let current = w.snapshot().await?;
		if nickname_change(&current.intent, &shared.authority, name)?.is_some() {
			return Err(registration_failure(name));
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
