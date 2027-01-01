//! Terminal view of the same resource rows the operator sees. Keep private
//! admission paths, revisions and request payloads out of the terminal.
mod plan;
mod target;
use super::baseline::{SHARED, session_name};
use plan::{Item, Plan, Section};
use serde_json::{Map, Value};
use std::{
	io::{self, Write},
	path::Path,
	time::{SystemTime, UNIX_EPOCH},
};

fn label(key: &str, target: &Value) -> String {
	if let Some(room) = key.strip_prefix("room/") {
		return format!("#{room}");
	}
	if let Some(name) = key.strip_prefix("session/") {
		let nick = session_name(target, name);
		return format!("Session for {nick} ({key})");
	}
	if let Some(name) = key.strip_prefix("bot/") {
		let spec = &target["bots"][name];
		let nickname = spec["nickname"].as_str().filter(|n| *n != name);
		let mut title = nickname.map_or_else(|| name.to_owned(), |nick| format!("{nick} [key {name}]"));
		if let (Some(harness), Some(permission)) = (spec["harness"].as_str(), spec["permission"].as_str()) {
			title.push_str(&format!(" ({harness}, {permission} mode)"));
		}
		if let Some(model) = spec["model"].as_str() {
			title.push_str(&format!("  model {model}"));
		}
		if let Some(effort) = spec["effort"].as_str() {
			title.push_str(&format!("  effort {effort}"));
		}
		if let Some(project) = spec["project"].as_str() {
			title.push_str(&format!(" in project {project}"));
		}
		return title;
	}
	if let Some(name) = key.strip_prefix("remove/") {
		return format!("Bot {name}");
	}
	if let Some(name) = key.strip_prefix("stop/") {
		return name.to_owned();
	}
	if key == "owner" {
		return format!("Shared session ({})", target["owner"].as_str().unwrap_or_default());
	}
	key.to_owned()
}

/// `root` and `lock` go into the command that applies the plan, so it runs
/// against the same deployment under the same maintenance lock.
pub fn print(report: &Value, root: &Path, lock: Option<&str>) -> io::Result<()> {
	let out = io::stdout().lock();
	let width = rustix::termios::tcgetwinsize(&out)
		.map(|size| usize::from(size.ws_col))
		.unwrap_or(80);
	write(out, report, root, lock, width.clamp(24, 100))
}

/// One shell word, whatever the path holds.
fn quoted(text: &str) -> String {
	format!("'{}'", text.replace('\'', r"'\''"))
}

/// A path as one shell word that opens from any directory. Only an empty path
/// has no absolute form, and a request naming one is refused before a plan.
fn placed(path: &Path) -> String {
	quoted(
		&std::path::absolute(path)
			.unwrap_or_else(|_| path.to_owned())
			.to_string_lossy(),
	)
}

// Wrap prose at word boundaries. Never split a name or confirmation digest.
fn line(out: &mut impl Write, width: usize, indent: usize, text: &str) -> io::Result<()> {
	let mut used = 0;
	for word in text.split_whitespace() {
		let len = word.chars().count();
		if used > 0 && used + 1 + len > width {
			writeln!(out)?;
			used = 0;
		}
		let pad = if used == 0 { indent } else { 1 };
		write!(out, "{word:>size$}", size = len + pad)?;
		used += pad + len;
	}
	writeln!(out)
}

fn messages(row: &Value) -> &[Value] {
	row["messages"].as_array().map(Vec::as_slice).unwrap_or_default()
}

// Only a shared suffix can be moved after the individual actions without
// changing the order in which a reader sees those actions.
fn shared_steps<'a>(items: &[Item<'a>]) -> &'a [Value] {
	let [(_, first), _, ..] = items else { return &[] };
	let mut common = messages(first);
	for (_, row) in &items[1..] {
		let count = common
			.iter()
			.rev()
			.zip(messages(row).iter().rev())
			.take_while(|(a, b)| a == b)
			.count();
		common = &common[common.len() - count..];
	}
	common
}

fn configuration(out: &mut impl Write, width: usize, target: &Value, rows: &Map<String, Value>) -> io::Result<()> {
	let Some(owner) = target["owner"].as_str() else {
		return Ok(());
	};
	let status = |key: &str| rows.get(key).and_then(|r| r["status"].as_str()).unwrap_or("unchecked");
	writeln!(out, "\nSaved configuration")?;
	line(out, width, 2, &format!("Shared session {owner} ({})", status("owner")))?;
	let Some(rooms) = target["rooms"].as_array().filter(|rooms| !rooms.is_empty()) else {
		return Ok(());
	};
	line(out, width, 2, "Room managers")?;
	for room in rooms {
		if let (Some(name), Some(policy)) = (room["name"].as_str(), room["policy"].as_str()) {
			let state = status(&format!("room/{name}"));
			let manager = room["manager"].as_str().unwrap_or(SHARED);
			let nick = session_name(target, manager);
			line(out, width, 4, &format!("#{name} ({policy}, {state}) managed by {nick}"))?;
		}
	}
	Ok(())
}

fn memberships(
	out: &mut impl Write,
	width: usize,
	rows: &Map<String, Value>,
	item: Item<'_>,
	cached: bool,
) -> io::Result<()> {
	let (key, bot) = item;
	let Some(name) = key.strip_prefix("bot/") else {
		return Ok(());
	};
	if !plan::summarizes(bot) {
		return Ok(());
	}
	let mut joined = Vec::new();
	let mut pending = Vec::new();
	for room in bot["rooms"].as_array().into_iter().flatten().filter_map(Value::as_str) {
		match rows.get(&format!("seat/{name}/{room}")) {
			// The room manager holds a seat through the room itself.
			None | Some(Value::Null) => continue,
			Some(row) if row["status"] == "current" => joined.push(room),
			Some(row) if cached && row["status"] == "pending" => pending.push(room),
			_ => {}
		}
	}
	for (title, names) in [("Member of", joined), ("Waiting to join", pending)] {
		if !names.is_empty() {
			line(out, width, 4, &format!("{title} #{}", names.join(", #")))?;
		}
	}
	Ok(())
}

fn write(mut out: impl Write, report: &Value, root: &Path, lock: Option<&str>, width: usize) -> io::Result<()> {
	let cached = report["updated"].as_u64();
	if let Some(updated) = cached {
		let age = SystemTime::now()
			.duration_since(UNIX_EPOCH)
			.ok()
			.and_then(|now| now.as_millis().checked_sub(updated.into()))
			.map(|ms| ms / 1000);
		let when = match age {
			Some(s @ 0..60) => format!("{s}s ago"),
			Some(s @ 60..3600) => format!("{}m ago", s / 60),
			Some(s) => format!("{}h ago", s / 3600),
			None => "time unavailable".into(),
		};
		writeln!(out, "Last controller report   {when}")?;
	}
	if let Some(receipt) = report["receipts"].as_array().and_then(|items| items.first()) {
		let status = if receipt["verified"] == true {
			"verified"
		} else {
			"not verified"
		};
		if let Some(node) = receipt["node"].as_str() {
			line(
				&mut out,
				width,
				0,
				&format!("Last operator request for {node} was {status}."),
			)?;
		}
		if let Some(reason) = receipt["reason"].as_str() {
			line(&mut out, width, 2, reason)?;
		}
	}
	let summary = report["summary"].as_str().unwrap_or("No deployment report available.");
	let Some(rows) = report["conditions"].as_object().filter(|rows| !rows.is_empty()) else {
		return writeln!(out, "{summary}");
	};
	let target = &report["target"];
	let Plan {
		groups,
		current,
		pending,
	} = Plan::new(rows, cached.is_some());
	line(&mut out, width, 0, summary)?;
	if pending + current > 0 {
		writeln!(out, "{pending} pending, {current} current")?;
	}
	if let Some(node) = report["active"]["node"].as_str() {
		line(&mut out, width, 0, &format!("Checking {}", label(node, target)))?;
	}
	configuration(&mut out, width, target, rows)?;
	for (section, items) in groups {
		writeln!(out, "\n{} ({})", section.title(), items.len())?;
		let common = if section == Section::Bots && cached.is_none() {
			shared_steps(&items)
		} else {
			&[]
		};
		let combine = cached.is_none() && matches!(section, Section::Bots | Section::Stops);
		for batch in items.chunk_by(|a, b| combine && a.1 == b.1) {
			for &(key, row) in batch {
				let title = row["access"].as_str().map_or_else(|| label(key, target), str::to_owned);
				let title = match row["managed"].as_bool() {
					Some(true) if section == Section::Absent => {
						format!("{title} (apply to clear the management record)")
					}
					Some(true)
						if key
							.strip_prefix("remove/")
							.is_some_and(|name| target["bots"][name].is_null()) =>
					{
						format!("{title} (managed, omitted from target)")
					}
					Some(true) => format!("{title} (managed)"),
					Some(false) if !key.starts_with("remove/") => format!("{title} (unmanaged)"),
					_ => title,
				};
				line(&mut out, width, 2, &title)?;
				memberships(&mut out, width, rows, (key, row), cached.is_some())?;
			}
			let row = batch[0].1;
			if !matches!(row["status"].as_str(), Some("pending" | "waiting"))
				|| (cached.is_none() && !row["access"].is_string())
			{
				let steps = messages(row);
				let individual = &steps[..steps.len() - common.len()];
				if batch.len() > 1 && batch.len() < items.len() && !individual.is_empty() {
					line(&mut out, width, 4, &format!("For these {} bots", batch.len()))?;
				}
				for text in individual.iter().filter_map(Value::as_str) {
					line(&mut out, width, 4, text)?;
				}
			}
			for need in row["needs"].as_array().into_iter().flatten().filter_map(Value::as_str) {
				let name = match need.strip_prefix("bot/") {
					Some(key) => session_name(target, key).to_owned(),
					None => label(need, target),
				};
				line(&mut out, width, 4, &format!("Requires {name}"))?;
			}
		}
		if !common.is_empty() {
			writeln!(out, "\n  For all {} bots", items.len())?;
			for text in common.iter().filter_map(Value::as_str) {
				line(&mut out, width, 4, text)?;
			}
		}
	}
	if let Some(digest) = report["confirm"].as_str() {
		if report["execution"]["actions"]
			.as_array()
			.is_some_and(|actions| actions.iter().any(|item| item["action"] == "destroy"))
		{
			line(
				&mut out,
				width,
				0,
				"Permanent removal erases local credentials, instructions and working copies. Backups and grants from other issuers survive.",
			)?;
		}
		writeln!(
			out,
			"\nApply every change in this plan:\nglowcap apps rooms deployment configure --dir {}{}{} --apply --confirm {digest}",
			placed(root),
			lock.map(|path| format!(" --maintenance-lock {}", placed(Path::new(path))))
				.unwrap_or_default(),
			report["node"]
				.as_str()
				.map(|n| format!(" --node {}", quoted(n)))
				.unwrap_or_default()
		)?;
	}
	if cached.is_some() && report["converged"] != true && report["active"].is_null() {
		line(&mut out, width, 0, "Run configure without --status for a fresh plan.")?;
	}
	Ok(())
}

#[cfg(test)]
mod tests;
