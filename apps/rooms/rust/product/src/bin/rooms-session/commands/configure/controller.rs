//! A plan revision is a short-lived, single-use offer. After interruption
//! always observe again. A queued repair never survives its controller.
use super::*;
use rooms_application::server::operations::operator::deployment::{Action, MAX_VIEW, Request};
use rooms_platform::storage;
use std::{
	fs,
	path::PathBuf,
	time::{Instant, SystemTime},
};
pub(super) fn load(source: &Path) -> Result<Baseline> {
	let cfg: Baseline = serde_json::from_slice(
		&storage::read(&source.join("baseline.json"), 1024 * 1024)?.ok_or("missing baseline.json")?,
	)?;
	cfg.validate()?;
	Ok(cfg)
}
pub(super) fn select(mut cfg: Baseline, node: Option<&str>) -> Result<Baseline> {
	let Some(node) = node else { return Ok(cfg) };
	cfg.retire.clear();
	if let Some(bot) = node.strip_prefix("bot/") {
		if !cfg.bots.iter().any(|n| n == bot) {
			return Err("unknown bot".into());
		}
		cfg.bots.retain(|n| n == bot);
		cfg.rename.retain(|r| r.to == bot);
		cfg.rooms.retain(|r| r.members.contains(&cfg.bots[0]));
		for r in &mut cfg.rooms {
			r.members.retain(|n| n == bot);
		}
	} else {
		cfg.bots.clear();
		cfg.rename.clear();
		if node == "owner" {
			cfg.rooms.clear()
		} else {
			let name = node
				.strip_prefix("room/")
				.ok_or("select owner, room/NAME or bot/NAME")?;
			cfg.rooms.retain(|r| r.name == name);
			if cfg.rooms.is_empty() {
				return Err("unknown room".into());
			}
			for r in &mut cfg.rooms {
				r.members.clear();
			}
		}
	}
	Ok(cfg)
}
pub(super) struct Publication {
	path: PathBuf,
	revision: String,
	reviewed: Option<Value>,
}
impl Publication {
	pub(super) fn check(&self, target: &Value) -> Result<()> {
		if self.reviewed.as_ref().is_some_and(|old| old["target"] != *target) {
			return Err("target changed since review".into());
		}
		Ok(())
	}
	pub(super) fn reviewed(&self, node: &str, events: &[Value]) -> bool {
		let Some(previous) = self.reviewed.as_ref() else {
			return true;
		};
		let Some(before) = previous["steps"].as_array() else {
			return false;
		};
		// Never silently pull a changed prerequisite into a one-node repair.
		events
			.iter()
			.filter(|e| e["status"] == "planned")
			.all(|e| e["target"] == node && before.contains(e))
	}
	pub(super) fn publish(&self, report: &mut Value, accepting: bool) -> Result<()> {
		report["revision"] = json!(self.revision);
		report["accepting"] = json!(accepting);
		report["updated"] = json!(SystemTime::now().duration_since(SystemTime::UNIX_EPOCH)?.as_millis());
		let bytes = serde_json::to_vec(report)?;
		if bytes.len() > MAX_VIEW {
			return Err("deployment view exceeds limit".into());
		}
		members::write(&self.path, &bytes)
	}
}
pub(super) async fn watch(options: &Options) -> Result<Value> {
	if ["apply", "baseline", "node", "json"]
		.iter()
		.any(|k| options.get(k).is_some())
	{
		return Err("use --watch with --dir alone".into());
	}
	let root = &options.state;
	let console = root.join("console");
	let view = console.join("view");
	let inbox = console.join("inbox");
	for dir in [&console, &view, &inbox] {
		storage::create_directory(dir)?;
	}
	let lock = fs::File::open(&console)?;
	lock.try_lock().map_err(|_| "deployment controller already running")?;
	let request = inbox.join("request");
	let claimed = console.join("claimed");
	let mut work = None;
	let mut reviewed = None;
	eprintln!("Watching baseline.json. Operators may request checks and repairs of saved targets.");
	loop {
		let publication = Publication {
			path: view.join("status.json"),
			revision: super::super::operation().map_err(|_| "cannot allocate revision")?,
			reviewed: reviewed.take(),
		};
		let node: Option<String> = work.take();
		let result = once(options, root, root, node.is_some(), node.as_deref(), Some(publication)).await?;
		if node.is_some() {
			continue;
		}
		let start = Instant::now();
		while start.elapsed() < Duration::from_secs(60) {
			tokio::time::sleep(Duration::from_secs(1)).await;
			match fs::rename(&request, &claimed) {
				Ok(()) => {}
				Err(e) if e.kind() == std::io::ErrorKind::NotFound => continue,
				Err(e) => return Err(e.into()),
			}
			// Treat the inbox as hostile. Never follow links or accept a large file.
			let meta = claimed.symlink_metadata()?;
			let input = if meta.is_file() && meta.len() <= 1024 {
				storage::read(&claimed, 1024)
					.ok()
					.flatten()
					.and_then(|bytes| String::from_utf8(bytes).ok())
			} else {
				None
			};
			fs::remove_file(&claimed)?;
			if let Some(action) = input.as_deref().and_then(Request::parse)
				&& result["revision"] == action.revision
				&& result["accepting"] == true
				&& let Action::Repair { node } = action.work
				&& result["steps"]
					.as_array()
					.is_some_and(|steps| steps.iter().any(|s| s["status"] == "planned" && s["target"] == node))
			{
				work = Some(node);
				reviewed = Some(result.clone());
			}
			break;
		}
	}
}
