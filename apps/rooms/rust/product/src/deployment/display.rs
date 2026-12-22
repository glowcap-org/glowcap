//! Terminal view of the same resource rows the operator sees. Keep private
//! admission paths, revisions and request payloads out of the terminal.
use serde_json::{Map, Value};
use std::{
	io::{self, Write},
	time::{SystemTime, UNIX_EPOCH},
};

fn label(key: &str, target: &Value) -> String {
	if let Some(room) = key.strip_prefix("room/") {
		return format!("#{room}");
	}
	if let Some(name) = key.strip_prefix("session/") {
		let nick = target["bots"][name]["nickname"].as_str().unwrap_or(name);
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
			title.push_str(&format!(" in {}", super::baseline::profile::project_dir(project)));
		}
		return title;
	}
	if let Some(name) = key.strip_prefix("stop/") {
		return name.to_owned();
	}
	if key == "owner" {
		return format!("Shared session ({})", target["owner"].as_str().unwrap_or_default());
	}
	key.to_owned()
}

pub fn print(report: &Value) -> io::Result<()> {
	let out = io::stdout().lock();
	let width = rustix::termios::tcgetwinsize(&out)
		.map(|size| usize::from(size.ws_col))
		.unwrap_or(80);
	write(out, report, width.clamp(24, 100))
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

// Room status covers the shared session. Bot memberships are verified by
// each bot's row, so keep them separate even when the room is current.
fn access(out: &mut impl Write, width: usize, target: &Value, rows: &Map<String, Value>) -> io::Result<()> {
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
			let manager = room["manager"].as_str().unwrap_or(super::baseline::SHARED);
			let nick = if manager == super::baseline::SHARED {
				owner
			} else {
				target["bots"][manager]["nickname"].as_str().unwrap_or(manager)
			};
			line(out, width, 4, &format!("#{name} ({policy}, {state})  {nick}"))?;
		}
	}
	Ok(())
}

fn write(mut out: impl Write, report: &Value, width: usize) -> io::Result<()> {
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
	let mut groups = std::collections::BTreeMap::<_, Vec<_>>::new();
	let mut current = 0;
	let mut pending_count = 0;
	for (key, row) in rows {
		pending_count += usize::from(row["status"] == "pending");
		let group = match row["status"].as_str() {
			Some("current") => {
				current += 1;
				if row["access"].is_string() {
					(8, "Current access")
				} else if key.starts_with("bot/") {
					(6, "Current bots")
				} else {
					continue;
				}
			}
			Some("unchecked") if cached.is_none() => continue,
			Some("unknown") => (0, "Outcome unknown"),
			Some("failed") => (1, "Needs attention"),
			Some("working") => (2, "In progress"),
			Some("pending") if key.starts_with("session/") => (4, "Bot sessions to prepare"),
			Some("pending") if key.starts_with("seat/") => (9, "Memberships to grant"),
			Some("pending") if row["access"].is_string() => (10, "Links to grant"),
			Some("pending") if key.starts_with("stop/") => (3, "Bots to stop"),
			Some("pending") if key.starts_with("bot/") => (5, "Bots to update"),
			Some("pending") => (4, "Session and rooms"),
			_ => (7, "Not checked"),
		};
		groups.entry(group).or_default().push((key, row));
	}
	line(&mut out, width, 0, summary)?;
	if pending_count + current > 0 {
		writeln!(out, "{pending_count} pending, {current} current")?;
	}
	if let Some(node) = report["active"]["node"].as_str() {
		line(&mut out, width, 0, &format!("Checking {}", label(node, target)))?;
	}
	access(&mut out, width, target, rows)?;
	for ((_, title), items) in groups {
		writeln!(out, "\n{title} ({})", items.len())?;
		let pending = items[0].1["status"] == "pending";
		let common = if pending && cached.is_none() && items.len() > 1 && items[0].0.starts_with("bot/") {
			let first = messages(items[0].1);
			let count = items[1..].iter().fold(first.len(), |limit, (_, row)| {
				first
					.iter()
					.rev()
					.zip(messages(row).iter().rev())
					.take(limit)
					.take_while(|(a, b)| a == b)
					.count()
			});
			&first[first.len() - count..]
		} else {
			&[]
		};
		// Describe adjacent identical changes once, retaining every affected name.
		for (i, batch) in items.chunk_by(|a, b| pending && a.1 == b.1).enumerate() {
			if i > 0 && (cached.is_none() || !pending) {
				writeln!(out)?;
			}
			for (key, check) in batch {
				let title = check["access"]
					.as_str()
					.map_or_else(|| label(key, target), str::to_owned);
				line(&mut out, width, 2, &title)?;
			}
			let row = batch[0].1;
			if let Some(rooms) = row["rooms"].as_array().filter(|rooms| !rooms.is_empty()) {
				let names = rooms.iter().filter_map(Value::as_str).collect::<Vec<_>>().join(", #");
				line(&mut out, width, 4, &format!("Membership in #{names}"))?;
			}
			if !pending || (cached.is_none() && !row["access"].is_string()) {
				let steps = messages(row);
				for text in steps[..steps.len() - common.len()].iter().filter_map(Value::as_str) {
					line(&mut out, width, 4, text)?;
				}
			}
			for need in row["needs"].as_array().into_iter().flatten().filter_map(Value::as_str) {
				line(&mut out, width, 4, &format!("Requires {}", label(need, target)))?;
			}
		}
		if !common.is_empty() {
			writeln!(out, "\n  For all {} bots", items.len())?;
			for text in common.iter().filter_map(Value::as_str) {
				line(&mut out, width, 4, text)?;
			}
		}
	}
	if cached.is_some() && report["converged"] != true && report["active"].is_null() {
		line(&mut out, width, 0, "Run configure without --status for a fresh plan.")?;
	}
	Ok(())
}

#[cfg(test)]
mod tests {
	use super::*;
	use serde_json::json;

	fn render(report: &Value) -> String {
		let mut out = Vec::new();
		write(&mut out, report, 40).unwrap();
		String::from_utf8(out).unwrap()
	}

	#[test]
	fn plan_keeps_different_grants_and_groups_shared_work() {
		let report = json!({
			"summary":"Review pending changes before applying.",
			"target":{"bots":{"desk":{"nickname":"scout","permission":"full","harness":"pi"}}},
			"conditions":{
				"owner":{"status":"current"},
				"room/work":{"status":"unknown","messages":["Check the room before trying again."]},
				"room/elsewhere":{"status":"unchecked"},
				"bot/desk":{"status":"pending","messages":["Invite to #work","Start bot"],"needs":["room/work"]},
				"bot/helper":{"status":"pending","messages":["Invite to #other","Start bot"]},
				"stop/old":{"status":"pending","messages":["Keep data"]}
			},
			"admissionDirectories":{"work":"private-path"}
		});
		let text = render(&report);
		assert!(text.lines().all(|l| l.len() <= 40), "{text}");
		assert!(text.contains("scout [key desk] (pi, full mode)"));
		assert!(text.contains("Requires #work"));
		assert!(text.contains("Invite to #work") && text.contains("Invite to #other"));
		assert_eq!(text.matches("Start bot").count(), 1);
		assert!(text.contains("For all 2 bots"));
		assert!(text.find("Outcome unknown").unwrap() < text.find("Bots to stop").unwrap());
		assert!(!text.contains("elsewhere") && !text.contains("private-path"));
	}

	#[test]
	fn show_the_manager_session_by_nickname_and_selectable_key() {
		let text = render(&json!({
			"summary":"Review pending changes before applying.",
			"target":{"bots":{"desk":{"nickname":"scout"}}},
			"conditions":{
				"session/desk":{"status":"pending","messages":["Prepare the bot session"]},
				"room/work":{"status":"pending","needs":["session/desk"]}
			}
		}));
		assert!(text.contains("Session for scout (session/desk)"));
		assert!(text.contains("Requires Session for scout"));
		assert!(text.contains("Prepare the bot session"));
	}

	#[test]
	fn status_shows_age_and_failure_even_when_a_plan_is_pending() {
		let mut report: Value =
			serde_json::from_str(include_str!("../../../../test/operator/deployment.json")).unwrap();
		report["updated"] = json!(0);
		let text = render(&report);
		assert!(text.contains("Last controller report"));
		assert!(text.contains("Shared session pat (current)"));
		assert!(text.contains("pat receives directory diagnostics"));
		assert!(text.contains("pat operates scout"));
		assert!(text.contains("Room managers"));
		assert!(text.contains("#desk (private, unknown)"));
		assert!(text.contains("Membership in #desk"));
		assert!(text.contains("Room creation unconfirmed."));
		assert!(!text.contains("Grant membership"));
		assert!(text.contains("Requires #desk"));
	}

	#[test]
	fn current_rooms_and_bots_still_show_their_access() {
		let mut report: Value =
			serde_json::from_str(include_str!("../../../../test/operator/deployment.json")).unwrap();

		for row in report["conditions"].as_object_mut().unwrap().values_mut() {
			row["status"] = json!("current");
			row["messages"] = json!([]);
			row["needs"] = json!([]);
		}
		let text = render(&report);
		assert!(text.contains("#desk (private, current)"));
		assert!(text.contains("Current bots (1)"));
		assert!(text.contains("local/example") && text.contains("high"));
		assert!(text.contains("scout [key desk]") && text.contains("/workspace/desk"));
		assert!(text.contains("Membership in #desk"));
		assert!(text.contains("Current access (3)"));
	}

	#[test]
	fn reset_instructions_keep_the_complete_confirmation() {
		let summary = format!("Reset preview\nConfirm with --reset --confirm {}", "a".repeat(64));
		assert_eq!(render(&json!({"summary":summary})), format!("{summary}\n"));
	}
}
