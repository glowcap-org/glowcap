//! The host can leave seats and revoke controls the member session issued.
//! It cannot delete another holder's saved links or act as another issuer.
use super::*;

use sha2::{Digest, Sha256};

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

async fn inspect(w: &Space, provider: &impl Provider, target: &Release) -> Result<(Vec<seats::Seat>, Vec<Grant>)> {
	Ok((
		seats::inventory(w).await?,
		grants(&provider.grants(&target.session).await?)?,
	))
}

// The bot's own grant can be among those revoked. Stop just that agent
// before leaving a seat, keeping its session available across retries.
async fn stop_agent(name: &str, provider: &impl Provider, writer: &host::Writer<'_>, target: &Release) -> Result<()> {
	let mut current = provider.release_target(writer, name, &target.generation).await?;
	if &current != target {
		return Err("Member changed during release. Preview again.".into());
	}
	let Some(agent) = current.agent.take() else {
		return Ok(());
	};
	let id = match agent {
		RetiringAgent::Running(id) => {
			idle(provider, &id).await?;
			id
		}
		RetiringAgent::Restarting(id) => id,
	};
	provider.stop_agent(writer, &id).await?;
	if provider.release_target(writer, name, &target.generation).await? != current {
		return Err("The agent did not stay stopped or its session changed. Preview release again.".into());
	}
	Ok(())
}

pub(in crate::deployment) async fn release(
	name: &str,
	provider: &impl Provider,
	writer: &host::Writer<'_>,
	target: &Release,
	confirm: Option<&str>,
) -> Result<Value> {
	let (_host, rt) = runtime(provider).await?;
	let result = bounded(execute(&rt, name, provider, writer, target, confirm)).await;
	rt.close(glowcap::PendingWork::Cancel).await?;
	result
}

async fn execute(
	rt: &Runtime,
	name: &str,
	provider: &impl Provider,
	writer: &host::Writer<'_>,
	target: &Release,
	confirm: Option<&str>,
) -> Result<Value> {
	let w = attach(rt, provider, &target.session).await?;
	let session = w.durable_name().await?;
	let stop = target.agent.is_some();
	let notice = if stop {
		"Stop the agent and keep its session running."
	} else {
		""
	};
	let reviewed = (&target.generation, &target.project, &target.session, &target.agent);
	if let Some((seat, id, base)) = seats::pending(&target.journal, &session)? {
		// An unrelated room outage must not prevent recovery. This approval
		// covers only the interrupted request, never a new seat or grant.
		let material = ("resume", name, reviewed, &seat, &id, base);
		let digest = rooms_application::fields::lower_hex(&Sha256::digest(serde_json::to_vec(&material)?));
		let Some(token) = confirm else {
			return Ok(
				json!({"ok":true, "confirm":digest, "release":{"bot":name,"project":target.project,"rooms":[seat.name],"grants":[],"resuming":true,"stopAgent":stop},
				"summary":format!("Finish the interrupted departure of {name} from {:?}. No other rooms or grants are included.\n{notice}\nConfirm with --release {name} --confirm {digest}", seat.name)}),
			);
		};
		if token != digest {
			return Err("The interrupted release changed. Preview --release again.".into());
		}
		stop_agent(name, provider, writer, target).await?;
		seats::release(&w, &seat, &target.journal, Some((&id, base))).await?;
		return Ok(
			json!({"ok":true,"resumed":name,"summary":format!("Departure confirmed. Run --release {name} again to review the remaining rooms and grants.")}),
		);
	}
	let (rooms, grants) = inspect(&w, provider, target).await?;

	let project = &target.project;
	if rooms.is_empty() && grants.is_empty() {
		return Ok(
			json!({"ok":true,"released":name,"summary":format!("{name} has no selected seats or locally controlled grants to release.")}),
		);
	}
	let material = ("release", name, reviewed, session, &rooms, &grants);
	let digest = rooms_application::fields::lower_hex(&Sha256::digest(serde_json::to_vec(&material)?));
	let Some(token) = confirm else {
		let names: Vec<_> = rooms.iter().map(|r| &r.name).collect();
		let mut summary = format!("Release {name} ({project})");
		if stop {
			summary.push('\n');
			summary.push_str(notice);
		}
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
			"release":{"bot":name,"project":project,"stopAgent":stop,"rooms":names,"grants":grants}
		}));
	};
	if token != digest {
		return Err("The release changed. Preview --release again.".into());
	}
	stop_agent(name, provider, writer, target).await?;
	for seat in &rooms {
		seats::release(&w, seat, &target.journal, None).await?;
	}
	for grant in &grants {
		provider.revoke(writer, &target.session, grant).await?;
	}
	let (left, active) = inspect(&w, provider, target).await?;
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
