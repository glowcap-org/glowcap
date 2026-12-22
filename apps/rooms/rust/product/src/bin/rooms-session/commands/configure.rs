//! Reconcile explicitly selected deployment state through the same workspace
//! capabilities as an attached page. Never edit a session's files.
mod controller;
mod profile;
mod report;
mod rooms;
use report::{Phase, Report};
mod capabilities;
mod creation;
mod members;
use super::Options;
use glowcap::{CaptpVersion, ConnectOptions, PendingWork, Runtime, RuntimeConfig, iroh};
use rooms_glowcap::client::{Client, workspace::Workspace};
use rooms_platform::HostPlatform;
use serde_json::{Value, json};
use std::time::Duration;
type Result<T> = std::result::Result<T, Box<dyn std::error::Error>>;
type Space = Workspace<HostPlatform>;
async fn docker(args: &[&str]) -> Result<String> {
	let out = tokio::time::timeout(
		Duration::from_secs(60),
		tokio::process::Command::new("docker")
			.args(args)
			.kill_on_drop(true)
			.output(),
	)
	.await??;
	if !out.status.success() {
		return Err("Docker request failed. Check deployment status.".into());
	}
	Ok(String::from_utf8(out.stdout)?.trim().to_owned())
}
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
use rooms_application::{
	content::session::{
		custody::{Coordinate, FieldKey, Role},
		workspace::{self, Conversation, Intent},
	},
	room::policy::RoomPolicy,
};
use rooms_glowcap::client::workspace::{Command, EffectStatus, Import, ResultImport};
use serde::Deserialize;
use std::collections::BTreeSet;

#[derive(Deserialize, serde::Serialize, Clone, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
struct Baseline {
	#[serde(default)]
	retire: Vec<String>,
	#[serde(default)]
	rename: Vec<Rename>,
	owner: String,
	#[serde(default)]
	operations: bool,
	#[serde(default)]
	operate_bots: bool,
	#[serde(default)]
	rooms: Vec<Room>,
	#[serde(default)]
	bots: std::collections::BTreeMap<String, profile::Bot>,
}
#[derive(Deserialize, serde::Serialize, Clone, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
struct Room {
	name: String,
	policy: String,
	#[serde(default)]
	members: profile::Members,
}
#[derive(Deserialize, serde::Serialize, Clone, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
struct Rename {
	from: String,
	to: String,
}
impl Baseline {
	fn validate(&self) -> Result<()> {
		use rooms_application::room::inbox::{nick_key, valid_nick};
		if self.rooms.len() > 64 || self.bots.len() + self.retire.len() > 64 {
			return Err("at most 64 rooms and 64 members per baseline".into());
		}
		let mut names = BTreeSet::new();
		if !valid_nick(&self.owner) {
			return Err("invalid owner nickname".into());
		}
		names.insert(nick_key(&self.owner));
		for bot in self
			.bots
			.keys()
			.chain(&self.retire)
			.chain(self.rename.iter().map(|r| &r.from))
		{
			if bot.len() > 32
				|| bot.starts_with('-')
				|| !valid_nick(bot)
				|| !bot
					.bytes()
					.all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == b'-')
				|| !names.insert(nick_key(bot))
			{
				return Err("invalid or repeated member".into());
			}
		}
		for bot in self.bots.values() {
			bot.validate()?;
		}
		let mut targets = BTreeSet::new();
		for r in &self.rename {
			if !self.bots.contains_key(&r.to) || !targets.insert(&r.to) {
				return Err("invalid rename".into());
			}
		}
		let mut rooms = BTreeSet::new();
		for room in &self.rooms {
			if room.name.trim() != room.name
				|| room.name.is_empty()
				|| room.name.encode_utf16().count() > 32
				|| room.name.chars().any(char::is_control)
				|| !rooms.insert(&room.name)
				|| RoomPolicy::from_preset(&room.policy).is_none()
			{
				return Err("invalid room, repeated room or unknown policy".into());
			}
			let mut seen = BTreeSet::new();
			if let profile::Members::Named(members) = &room.members {
				for member in members {
					if !self.bots.contains_key(member) || !seen.insert(member) {
						return Err("undeclared or repeated room member".into());
					}
				}
			}
		}
		Ok(())
	}
}
fn home(intent: &Intent) -> Result<&workspace::Directory> {
	let mut homes = intent.directories.as_slice().iter().filter(|d| d.home);
	homes
		.next()
		.filter(|_| homes.next().is_none())
		.ok_or("expected one home directory".into())
}
fn key<T>() -> Result<FieldKey<T>> {
	Ok(serde_json::from_value(json!(
		super::operation().map_err(|_| "entropy unavailable")?
	))?)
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
use std::path::Path;
async fn find(path: &Path, kind: &str) -> Result<Option<String>> {
	if !path.try_exists()? {
		return Ok(None);
	}
	let path = path.canonicalize()?;
	let filter = format!("label=com.docker.compose.project.working_dir={}", path.display());
	let name = format!("label=com.docker.compose.service={kind}");
	let id = docker(&["ps", "--no-trunc", "-q", "--filter", &filter, "--filter", &name]).await?;
	if id.is_empty() {
		return Ok(None);
	}
	if id.len() != 64 || !id.bytes().all(|b| b.is_ascii_hexdigit()) {
		return Err(format!("expected one running {kind} for {}", path.display()).into());
	}
	let health = docker(&["inspect", "-f", "{{.State.Status}} {{.State.Health.Status}}", &id]).await?;
	if health != "running healthy" {
		return Err(format!("{kind} is {health}. Check its health and logs").into());
	}
	Ok(Some(id))
}

struct Deployment<'a> {
	root: &'a Path,
	source: &'a Path,
	cfg: &'a Baseline,
	rt: &'a Runtime,
}
impl Deployment<'_> {
	async fn owner(&self, phase: Phase, report: &mut Report) -> Result<Option<Space>> {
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
		let restart = members::prepare(self.root, self.source, self.cfg, name, apply, changes).await?;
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
	async fn pass(&self, phase: Phase, report: &mut Report) {
		let apply = phase == Phase::Apply;
		let cfg = self.cfg;
		let owner = "owner";
		report.event(phase, owner, "checking", "shared session and directory access");
		let shared = match bounded(self.owner(phase, report)).await {
			Ok(w) => w,
			Err(e) => {
				report.fail(
					phase,
					owner,
					e.as_ref(),
					"Check deployment status, home directory and existing grants.",
				);
				for r in &cfg.rooms {
					report.event(
						phase,
						&format!("room/{}", r.name),
						"skipped",
						"shared session unavailable",
					);
				}
				for m in cfg.bots.keys() {
					report.event(phase, &format!("bot/{m}"), "skipped", "shared session unavailable");
				}
				return;
			}
		};
		let mut targets = Vec::new();
		let mut unavailable = BTreeSet::new();
		for desired in &cfg.rooms {
			let name = &format!("room/{}", desired.name);
			let mut changes = vec![];
			let target = if let Some(w) = &shared {
				report.event(phase, name, "checking", "management, membership and policy");
				let result = bounded(rooms::target(self.root, self.rt, w, desired, apply, &mut changes)).await;
				match result {
					Ok(target) => target,
					Err(e) => {
						report.fail(
							phase,
							name,
							e.as_ref(),
							"Check the room identity and manager seat before retrying.",
						);
						unavailable.insert(&desired.name);
						continue;
					}
				}
			} else {
				changes.push(format!(
					"manage #{} as {} after registration",
					desired.name, desired.policy
				));
				None
			};
			report.record(phase, name, changes);
			targets.push((desired, target));
		}
		for member in cfg.bots.keys() {
			let name = &format!("bot/{member}");
			if cfg
				.rooms
				.iter()
				.any(|r| unavailable.contains(&r.name) && r.members.includes(member))
			{
				report.event(phase, name, "skipped", "required room unavailable");
				continue;
			}
			report.event(
				phase,
				name,
				if apply { "reconciling" } else { "checking" },
				"member profile, service and seats",
			);
			let mut changes = vec![];
			match self
				.member(member, shared.as_ref(), &targets, apply, &mut changes)
				.await
			{
				Ok(()) => report.record(phase, name, changes),
				Err(e) => report.fail(
					phase,
					name,
					e.as_ref(),
					"Check bots status and the member session. Let active turns finish before restarting.",
				),
			}
		}
		for retired in &cfg.retire {
			let name = &format!("retire/{retired}");
			if report.failed && apply {
				report.event(phase, name, "skipped", "retain until replacements succeed");
				continue;
			}
			let mut changes = vec![];
			match members::retire(self.root, retired, apply, &mut changes).await {
				Ok(()) => report.record(phase, name, changes),
				Err(e) => report.fail(phase, name, e.as_ref(), "Inspect active work before stopping this bot."),
			}
		}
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
pub(super) async fn run(options: &Options) -> Result<Value> {
	let root = options.state.as_path();
	let source = options.get("baseline").map_or(root, Path::new);
	let apply = options.get("apply") == Some("true");
	if options.get("watch") == Some("true") {
		return controller::watch(options).await;
	}
	once(options, root, source, apply, options.get("node"), None).await
}
async fn once(
	options: &Options,
	root: &Path,
	source: &Path,
	apply: bool,
	node: Option<&str>,
	publish: Option<controller::Publication>,
) -> Result<Value> {
	let mut report = Report::new(options.get("json") == Some("true") || publish.is_some(), publish);
	let result: Result<()> = async {
		let _maintenance = if options.get("watch") == Some("true") {
			options
				.get("maintenance-lock")
				.map(|p| -> Result<_> {
					let file = std::fs::File::open(p)?;
					file.try_lock().map_err(|_| "Host maintenance in progress")?;
					Ok(file)
				})
				.transpose()?
		} else {
			None
		};
		let lock = std::fs::File::open(root)?;
		lock.try_lock().map_err(|_| "another configuration is in progress")?;
		let cfg = controller::load(source)?;
		report.target(&cfg)?;
		let cfg = controller::select(cfg, node)?;
		let provider = iroh::provider(rooms_platform::serving::iroh_config(iroh::Reachability::Discovery));
		let host = glowcap::Host::with_options(rooms_glowcap::host_options())?;
		let rt = Runtime::open(RuntimeConfig::providers([provider]).adopt_host(&host)).await?;
		let deployment = Deployment {
			root,
			source,
			cfg: &cfg,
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
		if apply && report.failed {
			report.event(
				Phase::Apply,
				"deployment",
				"skipped",
				"preflight failed. Nothing changed.",
			);
		} else if apply && report.dirty {
			deployment.pass(Phase::Apply, &mut report).await;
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

#[cfg(test)]
mod tests {
	use super::*;
	fn baseline() -> Baseline {
		serde_json::from_value(json!({"owner":"pat","bots":{"one":{"harness":"claude","permission":"safe"},"two":{"harness":"pi","permission":"full"}},"rooms":[
 {"name":"a","policy":"private","members":"all"},{"name":"b","policy":"open","members":["two"]}],
 "rename":[{"from":"prior","to":"one"}],"retire":["other"]}))
		.unwrap()
	}
	#[test]
	fn branch_scopes_exclude_retirements_and_unrelated_members() {
		let rooms = controller::select(baseline(), Some("rooms")).unwrap();
		assert!(rooms.retire.is_empty() && rooms.bots.is_empty() && rooms.rename.is_empty());
		assert_eq!(rooms.rooms.len(), 2);
		assert!(rooms.rooms.iter().all(|r| r.members.empty()));
		let mut cfg = baseline();
		cfg.rooms[1].members = Default::default();
		let bots = controller::select(cfg, Some("bots")).unwrap();
		assert!(bots.retire.is_empty());
		assert_eq!(bots.rooms.len(), 1);
		assert_eq!(bots.bots.into_keys().collect::<Vec<_>>(), ["one", "two"]);
	}
	#[test]
	fn selecting_a_bot_never_stops_another_member_or_writes_an_unrelated_room() {
		let cfg = controller::select(baseline(), Some("bot/one")).unwrap();
		cfg.validate().unwrap();
		assert!(cfg.retire.is_empty());
		assert_eq!(cfg.bots.into_keys().collect::<Vec<_>>(), ["one"]);
		assert_eq!(cfg.rooms.len(), 1);
		assert!(cfg.rooms[0].members.includes("one"));
		assert_eq!(cfg.rename[0].from, "prior");
		for bad in ["bot/../one", "bot/other", "room/missing", "retire/other", ""] {
			assert!(controller::select(baseline(), Some(bad)).is_err());
		}
	}
	#[test]
	fn reject_overlapping_or_ambiguous_targets_before_writes() {
		let cfg = baseline();
		cfg.validate().unwrap();
		for name in ["../one", "two", "prior", "pat"] {
			let mut invalid = cfg.clone();
			invalid.retire.push(name.into());
			assert!(invalid.validate().is_err());
		}
		let mut cfg = cfg;
		cfg.rooms.push(cfg.rooms[0].clone());
		assert!(cfg.validate().is_err());
	}
	#[test]
	fn uncertainty_survives_a_later_success_and_never_prints_a_link() {
		let mut report = Report::new(true, None);
		let cause = std::io::Error::other("bad ocapn://secret");
		report.fail(Phase::Apply, "room/a", &cause, "Check the session.");
		report.record(Phase::Verify, "room/a", vec![]);
		let value = report.finish(true).unwrap();
		assert_eq!(value["steps"][0]["status"], "unconfirmed");
		assert_eq!(value["converged"], false);
		assert!(!value.to_string().contains("secret"));
	}
}
