//! Translate reviewed Rooms operations into Compose service and CLI calls.
use super::*;
use processes::selected;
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
		self.member(root, key, |view, path| {
			Ok(selected(view, path, "member-session")?.map(SessionId))
		})
		.await
	}
	async fn agent(&self, root: &Path, key: &str) -> Result<Option<AgentId>> {
		self.member(root, key, |view, path| Ok(selected(view, path, "bot")?.map(AgentId)))
			.await
	}
	async fn running(&self, root: &Path, key: &str) -> Result<Running> {
		self.member(root, key, |view, path| {
			Ok(Running {
				agent: selected(view, path, "bot")?.map(AgentId),
				session: selected(view, path, "member-session")?.map(SessionId),
			})
		})
		.await
	}
	fn project(&self, root: &Path, key: &str) -> Result<Option<String>> {
		member_project(&root.join("bots").join(key))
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
	async fn stop(&self, w: &Writer<'_>, key: &str, reviewed: &Running) -> Result<()> {
		if reviewed.empty() || self.cached() || &self.running(w.root, key).await? != reviewed {
			return Err("Workloads changed before stop. Review a new plan.".into());
		}
		w.bots("down", &[key]).await
	}
}

async fn rooms(id: &str, args: &[&str]) -> Result<String> {
	let mut command = vec!["exec", id, "/runtime/bin/glowcap", "apps", "rooms"];
	command.extend_from_slice(args);
	docker(&command).await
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
	async fn register(&self, _: &Writer<'_>, id: &SessionId, name: &str) -> Result<()> {
		rooms(
			&id.0,
			&[
				"session",
				"join",
				"--dir=/session-state",
				"--home-locator=http://directory:8080/locator",
				&format!("--nick={name}"),
				"--exact-nick",
			],
		)
		.await?;
		Ok(())
	}
	async fn grants(&self, id: &SessionId) -> Result<Value> {
		let text = rooms(&id.0, &["session", "access", "list", "--dir=/session-state"])
			.await
			.map_err(|_| "Cannot read the member’s access list. Check its session and installed version.")?;
		Ok(serde_json::from_str(&text)?)
	}
	async fn revoke(&self, _: &Writer<'_>, id: &SessionId, grant: &Grant) -> Result<()> {
		let text = rooms(
			&id.0,
			&[
				"session",
				"access",
				"revoke",
				"--dir=/session-state",
				&format!("--id={}", grant.id),
				&format!("--if-entry={}:{}", grant.slot, grant.generation),
			],
		)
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
impl Storage for Docker {
	async fn removals(&self, root: &Path, names: &[Arc<str>]) -> Result<BTreeMap<String, Option<String>>> {
		Ok(removals(root, names)
			.await?
			.into_iter()
			.map(|(key, row)| (key, row.map(|r| r.reason)))
			.collect())
	}
	async fn release_target(&self, w: &Writer<'_>, key: &str, generation: &str) -> Result<Release> {
		let reply = self.remove(w, key, generation, None).await?;
		if reply["ok"] != true {
			return Err(reply["summary"]
				.as_str()
				.unwrap_or("Cannot verify member storage.")
				.to_owned()
				.into());
		}
		let session = self
			.session(w.root, key)
			.await?
			.ok_or("Release needs the original member session running. Check deployment bots status.")?;
		if reply["removal"]["services"]["session"] != session.0 {
			return Err("The member session changed. Preview again.".into());
		}
		Ok(Release {
			session,
			project: reply["removal"]["project"].as_str().ok_or("Missing project.")?.into(),
			digest: reply["confirm"]
				.as_str()
				.ok_or("Missing local inventory digest.")?
				.into(),
			journal: w.root.join("bots").join(key).join("release.json"),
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
