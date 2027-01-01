//! Translate reviewed Rooms operations into Compose service and CLI calls.
use super::*;
use profile::Bot;
impl Provider for Docker {}
impl Workloads for Docker {
	async fn snapshot(&self, root: &Path) -> Result<Self> {
		Self::inventory(root).await
	}
	fn cached(&self) -> bool {
		self.is_snapshot()
	}
	async fn base(&self, root: &Path) -> Result<(SessionId, DirectoryId)> {
		let (s, d) = self.base_ids(root).await?;
		Ok((SessionId(s), DirectoryId(d)))
	}
	async fn session(&self, root: &Path, key: &str) -> Result<Option<SessionId>> {
		self.member(root, key, |project| {
			Ok(project.selected("member-session")?.map(SessionId))
		})
		.await
	}
	async fn agent(&self, root: &Path, key: &str) -> Result<Option<AgentId>> {
		self.member(root, key, |project| Ok(project.selected("bot")?.map(AgentId)))
			.await
	}
	async fn running(&self, root: &Path, key: &str) -> Result<Running> {
		self.member(root, key, |project| {
			Ok(Running {
				agent: project.selected("bot")?.map(AgentId),
				session: project.selected("member-session")?.map(SessionId),
			})
		})
		.await
	}
	fn project(&self, root: &Path, key: &str) -> Result<Option<String>> {
		let bots = root.join("bots");
		directory(&bots)?;
		directory(&bots.join(key))?;
		member_project(&bots.join(key))
	}
	async fn status(&self, agent: &AgentId) -> Result<Value> {
		let text = rooms(&agent.0, &["bot", "status", "--dir=/bot-state"]).await?;
		Ok(serde_json::from_str(&text)?)
	}
	fn workdir(&self, spec: &Bot) -> String {
		compose::workdir(spec)
	}
	async fn initialize(&self, w: &Writer<'_>, key: &str) -> Result<()> {
		w.bots("init", &[key]).await
	}
	async fn start_session(&self, w: &Writer<'_>, key: &str) -> Result<()> {
		w.bots("init", &["--locator", "http://directory:8080/locator", key])
			.await
	}
	async fn start_agent(&self, w: &Writer<'_>, key: &str) -> Result<()> {
		w.bots("up", &[key]).await
	}
	async fn stop_agent(&self, w: &Writer<'_>, agent: &AgentId) -> Result<()> {
		w.docker(&["stop", "--time", "30", &agent.0]).await?;
		Ok(())
	}
	async fn stop(&self, w: &Writer<'_>, key: &str, reviewed: &Running) -> Result<()> {
		if reviewed.empty() || self.cached() || &self.running(w.root, key).await? != reviewed {
			return Err("Workloads changed before stop. Review a new plan.".into());
		}
		// Compose down resolves its targets again by name and can sweep
		// up a replacement. Stop only the reviewed IDs, agent first.
		for id in [
			reviewed.agent.as_ref().map(|a| &a.0),
			reviewed.session.as_ref().map(|s| &s.0),
		]
		.into_iter()
		.flatten()
		{
			w.docker(&["stop", "--time", "30", id]).await?;
			w.docker(&["rm", id]).await?;
		}
		Ok(())
	}
}

fn rooms_args<'a>(id: &'a str, args: &[&'a str]) -> Vec<&'a str> {
	let mut command = vec!["exec", id, "/runtime/bin/glowcap", "apps", "rooms"];
	command.extend_from_slice(args);
	command
}
async fn rooms(id: &str, args: &[&str]) -> Result<String> {
	docker(&rooms_args(id, args)).await
}
impl Connections for Docker {
	fn transport(&self) -> glowcap::RuntimeConfig {
		use glowcap::{RuntimeConfig, iroh};
		RuntimeConfig::providers([iroh::provider(rooms_platform::serving::iroh_config(
			iroh::Reachability::Discovery,
		))])
	}
	async fn workspace(&self, id: &SessionId) -> Result<String> {
		rooms(&id.0, &["session", "ready", "--file=/run/rooms-session/use.sturdyref"]).await
	}
	async fn locator(&self, id: &DirectoryId) -> Result<String> {
		rooms(&id.0, &["locator"]).await
	}
	async fn capabilities(&self, id: &DirectoryId) -> Result<String> {
		rooms(&id.0, &["capabilities"]).await
	}
	async fn operator_link(&self, id: &AgentId) -> Result<String> {
		docker(&["exec", &id.0, "cat", "/bot-state/operator.link"]).await
	}
	async fn register(&self, w: &Writer<'_>, id: &SessionId, name: &str) -> Result<()> {
		w.docker(&rooms_args(
			&id.0,
			&[
				"session",
				"join",
				"--dir=/session-state",
				"--home-locator=http://directory:8080/locator",
				&format!("--nick={name}"),
				"--exact-nick",
			],
		))
		.await?;
		Ok(())
	}
	async fn grants(&self, id: &SessionId) -> Result<Value> {
		let text = rooms(&id.0, &["session", "access", "list", "--dir=/session-state"])
			.await
			.map_err(|_| "Cannot read the member’s access list. Check its session and installed version.")?;
		Ok(serde_json::from_str(&text)?)
	}
	async fn revoke(&self, w: &Writer<'_>, id: &SessionId, grant: &Grant) -> Result<()> {
		let text = w
			.docker(&rooms_args(
				&id.0,
				&[
					"session",
					"access",
					"revoke",
					"--dir=/session-state",
					&format!("--id={}", grant.id),
					&format!("--if-entry={}:{}", grant.slot, grant.generation),
				],
			))
			.await
			.map_err(|_| "Could not verify revocation. Preview --release again to see which grants remain.")?;
		let reply: Value = serde_json::from_str(&text)?;
		if reply["ok"] != true || reply["state"] != "revoked" || reply["id"] != grant.id {
			return Err("Revocation unconfirmed. Preview --release again.".into());
		}
		Ok(())
	}
}
impl Workspaces for Docker {
	type Inputs = inputs::Inputs;
	type Changes = inputs::Changes;
	async fn changes(&self, inputs: &Self::Inputs, root: &Path, key: &str, spec: &Bot) -> Result<Self::Changes> {
		inputs.changes(root, key, spec).await
	}
}
// Only the explicit local-only recovery command can omit the final
// offline proof. Never use its digest for a deployment apply.
async fn verified_removal(w: &Writer<'_>, key: &str, generation: &str, confirm: Option<&str>) -> Result<Value> {
	let mut args = vec![key, "--generation", generation, "--verify-release"];
	if let Some(value) = confirm {
		args.extend(["--confirm", value]);
	}
	let reply: Value = serde_json::from_slice(&w.cli(&["retire"], &args).await?)?;
	if reply["ok"] != true {
		return Err(Fault::Said(
			reply["summary"]
				.as_str()
				.unwrap_or("Cannot verify local storage.")
				.to_owned(),
		));
	}
	Ok(reply)
}

impl Storage for Docker {
	async fn finish_removal(&self, w: &Writer<'_>, key: &str, generation: &str, digest: &str) -> Result<()> {
		let reply = verified_removal(w, key, generation, Some(digest)).await?;
		if reply["removed"] != key {
			return Err("Local deletion could not be verified.".into());
		}
		Ok(())
	}
	async fn removals(&self, root: &Path, names: &[Arc<str>]) -> Result<Removals> {
		removals(root, names).await
	}
	async fn release_target(&self, w: &Writer<'_>, key: &str, generation: &str) -> Result<Release> {
		let directory = w.root.join("bots").join(key);
		let inbox = directory.join("admin-inbox");
		if inbox.is_symlink() || inbox.try_exists()? {
			return Err("The management inbox cannot be retired.".into());
		}
		// Relinquishing live authority does not require permission to
		// erase the member’s files, checkouts or Docker volumes.
		let (project, session, agent) = self
			.member(w.root, key, |project| {
				Ok(Some((
					project.name.to_owned(),
					project.selected("member-session")?,
					project.retiring_agent()?,
				)))
			})
			.await?
			.ok_or("No member services found. Start the original session before releasing access.")?;
		let session = SessionId(
			session.ok_or("Release needs the original member session running. Check deployment bots status.")?,
		);
		Ok(Release {
			generation: generation.to_owned(),
			agent,
			session,
			project,
			journal: directory.join("release.json"),
		})
	}
	async fn preview_removal(&self, w: &Writer<'_>, key: &str, generation: &str) -> Result<Removal> {
		#[derive(serde::Deserialize)]
		struct Inventory {
			project: String,
			directory: String,
			verifier: Option<String>,
			session_running: bool,
			running: bool,
			outstanding: Value,
			storage: Volumes,
			workspaces: Vec<Checkout>,
			services: Services,
		}
		#[derive(serde::Deserialize)]
		struct Volumes {
			present: Vec<String>,
		}
		#[derive(serde::Deserialize)]
		struct Checkout {
			name: String,
		}
		#[derive(serde::Deserialize)]
		struct Services {
			bot: Option<String>,
			session: Option<String>,
		}
		let mut reply = verified_removal(w, key, generation, None).await?;
		let plan: Inventory = serde_json::from_value(reply["removal"].take())?;
		if !plan.outstanding.is_null() {
			return Err("Resolve the interrupted departure before deleting this bot.".into());
		}
		let session = if plan.session_running {
			Some(SessionId(
				plan.services.session.ok_or("Missing live session identity.")?,
			))
		} else {
			if plan.running {
				return Err("Stop the agent or restore its original session before removal.".into());
			}
			None
		};
		let agent = if plan.running {
			Some(AgentId(plan.services.bot.ok_or("Missing live agent identity.")?))
		} else {
			None
		};
		Ok(Removal {
			running: Running { session, agent },
			verify_session: plan.verifier.is_some(),
			project: plan.project,
			directory: plan.directory,
			volumes: plan.storage.present,
			workspaces: plan.workspaces.into_iter().map(|c| c.name).collect(),
			confirm: serde_json::from_value(reply["confirm"].take())?,
			after_stop: serde_json::from_value(reply["afterStop"].take())?,
		})
	}
	async fn remove(&self, w: &Writer<'_>, key: &str, generation: &str, confirm: Option<&str>) -> Result<Value> {
		let mut args = vec![key, "--generation", generation];
		if let Some(value) = confirm {
			args.extend(["--confirm", value]);
		}
		Ok(serde_json::from_slice(&w.cli(&["retire"], &args).await?)?)
	}
}
impl Lifecycle for Docker {
	async fn reset(
		&self,
		w: &Writer<'_>,
		cfg: &Baseline,
		removals: &[Arc<str>],
		confirm: Option<&str>,
	) -> Result<Reset<Self::Inputs>> {
		let inventory = reset::Inventory::read(w, cfg, removals).await?;
		Ok(match confirm {
			Some(digest) => Reset::Rebuilt(inventory.rebuild(digest).await?),
			None => Reset::Preview(inventory.preview(cfg)?),
		})
	}
}
