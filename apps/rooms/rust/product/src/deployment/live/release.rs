//! The host can leave seats and revoke controls the member session issued.
//! It cannot delete another holder's saved links or act as another issuer.
use super::*;
use serde::Serialize;
use sha2::{Digest, Sha256};

#[derive(Deserialize, Serialize)]
struct Grant {
	id: String,
	slot: u32,
	generation: u64,
}

fn grants(reply: &Value) -> Result<Vec<Grant>> {
	if reply["ok"] != true {
		return Err("Cannot list the member session’s grants.".into());
	}
	let mut grants = Vec::new();
	for row in reply["accesses"].as_array().ok_or("Missing access inventory.")? {
		if row["state"] == "revoked" || row["issuedHere"] == false && row["id"].is_string() {
			continue;
		}
		if row["issuedHere"] != true || !matches!(row["state"].as_str(), Some("paused" | "active")) {
			return Err("Inspect session access list. A grant has no verified local control.".into());
		}
		grants.push(serde_json::from_value(row.clone())?);
	}
	Ok(grants)
}

async fn access(container: &str, verb: &str, args: &[&str]) -> Result<Value> {
	let mut cmd = vec![
		"exec",
		container,
		"/runtime/bin/glowcap",
		"apps",
		"rooms",
		"session",
		"access",
		verb,
		"--dir=/session-state",
	];
	cmd.extend_from_slice(args);
	let text = docker(&cmd).await.map_err(|_| match verb {
		"list" => "Cannot read the member’s access list. Check its session and installed version.",
		_ => "Could not verify revocation. Preview --release again to see which grants remain.",
	})?;
	Ok(serde_json::from_str(&text)?)
}

async fn inspect(w: &Space, container: &str, journal: &Path) -> Result<(Vec<seats::Seat>, Vec<Grant>)> {
	let mut rooms = seats::inventory(w).await?;
	if let Some(seat) = seats::pending(journal)? {
		rooms.retain(|s| *s != seat);
		rooms.insert(0, seat);
	}
	Ok((rooms, grants(&access(container, "list", &[]).await?)?))
}

pub(in crate::deployment) async fn release(
	name: &str,
	container: &str,
	journal: &Path,
	local: &Value,
	confirm: Option<&str>,
) -> Result<Value> {
	let (_host, rt) = runtime().await?;
	let result = bounded(execute(&rt, name, container, journal, local, confirm)).await;
	rt.close(glowcap::PendingWork::Cancel).await?;
	result
}

async fn execute(
	rt: &Runtime,
	name: &str,
	container: &str,
	journal: &Path,
	local: &Value,
	confirm: Option<&str>,
) -> Result<Value> {
	let w = attach(rt, container).await?;
	let (rooms, grants) = inspect(&w, container, journal).await?;

	let project = local["removal"]["project"].as_str().ok_or("Missing project.")?;
	if rooms.is_empty() && grants.is_empty() {
		return Ok(
			json!({"ok":true,"released":name,"summary":format!("{name} has no selected seats or locally controlled grants to release.")}),
		);
	}
	let reviewed = local["confirm"].as_str().ok_or("Missing local inventory digest.")?;
	let material = ("release", name, reviewed, w.durable_name().await?, &rooms, &grants);
	let digest = rooms_application::fields::lower_hex(&Sha256::digest(serde_json::to_vec(&material)?));
	let Some(token) = confirm else {
		let names: Vec<_> = rooms.iter().map(|r| &r.name).collect();
		let mut summary = format!("Release {name} ({project})");
		for room in &names {
			summary.push_str(&format!("\nLeave room {room:?}"));
		}
		for grant in &grants {
			summary.push_str(&format!(
				"\nRevoke access {:?} ({}:{})",
				grant.id, grant.slot, grant.generation
			));
		}
		summary.push_str(&format!(
			"\nThis can disconnect the bot. Files and backups stay in place.\nConfirm with --release {name} --confirm {digest}"
		));
		return Ok(json!({
			"ok":true,"summary":summary,"confirm":digest,
			"release":{"bot":name,"project":project,"rooms":names,"grants":grants}
		}));
	};
	if token != digest {
		return Err("The release changed. Preview --release again.".into());
	}
	for seat in &rooms {
		seats::release(&w, seat, journal).await?;
	}
	for grant in &grants {
		let reply = access(
			container,
			"revoke",
			&[
				&format!("--id={}", grant.id),
				&format!("--if-entry={}:{}", grant.slot, grant.generation),
			],
		)
		.await?;
		if reply["ok"] != true || reply["state"] != "revoked" || reply["id"] != grant.id {
			return Err("Revocation unconfirmed. Preview --release again.".into());
		}
	}
	let (left, active) = inspect(&w, container, journal).await?;
	if !left.is_empty() || !active.is_empty() {
		return Err("The session has more seats or grants. Preview --release again.".into());
	}
	Ok(
		json!({"ok":true,"released":name,"summary":format!("{name} left {} rooms and revoked {} grants. Review local deletion with --remove {name}.",rooms.len(),grants.len())}),
	)
}

#[test]
fn only_confirmed_issuer_controls_are_actionable() -> Result<()> {
	let active = json!({"id":"agent","issuedHere":true,"slot":2,"generation":44,"state":"paused"});
	let list = json!({"ok":true,"accesses":[active,{"state":"revoked"},{"state":"active","id":"external","issuedHere":false}]});
	let entries = grants(&list)?;
	assert_eq!(entries.len(), 1);
	assert!(grants(&json!({"ok":true,"accesses":[{"id":null,"issuedHere":false,"state":"active"}]})).is_err());
	assert_eq!(entries[0].generation, 44);
	assert!(grants(&json!({"ok":true,"accesses":[{"state":"active","id":"agent"}]})).is_err());
	Ok(())
}
