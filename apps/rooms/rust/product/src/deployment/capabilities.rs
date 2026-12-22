//! Import only the deployment's boot authorities. The timeline listener
//! binds the directory's loopback device, outside the session's network.
use super::*;
use rooms_application::{server::operations::bundle::Draft, session::operations::mutation::Kind};
use rooms_glowcap::client::workspace::OperationsSelection;
use sha2::{Digest, Sha256};

pub(super) async fn import(rt: &Runtime, coordinate: Coordinate, link: &str) -> Result<Import> {
	let reference = tokio::time::timeout(Duration::from_secs(15), rt.host().enliven(link)).await??;
	Ok(Import {
		coordinate,
		reference,
		uri: Some(link.to_owned()),
	})
}
pub(super) async fn operations(
	rt: &Runtime,
	w: &Space,
	intent: &Intent,
	dir: &str,
	approved: Option<&[Change]>,
) -> Result<Vec<Change>> {
	let text = docker(&["exec", dir, "/runtime/bin/glowcap", "apps", "rooms", "capabilities"]).await?;
	let bundle = Draft::parse(&text, true).map_err(|_| "invalid directory capabilities")?;
	let original = OperationsSelection::from_intent(intent)?;
	let mut replacement = original.clone();

	let mut missing = vec![];
	let mut imports = vec![];
	for (id, link) in bundle.entries() {
		let kind = match id {
			"operator" => None,
			"irc" => Some(Kind::IrcGateway),
			"peering" => Some(Kind::Peering),
			"listeners" => Some(Kind::Listeners),
			"diagnostics" => Some(Kind::Diagnostics),
			"trace" if link.starts_with("ocapn://127.0.0.1%3A") => {
				continue;
			}
			"trace" => Some(Kind::Trace),
			_ => return Err("unknown operations capability".into()),
		};
		let existing = match kind {
			None => original
				.operators
				.as_slice()
				.first()
				.map(|k| Coordinate::new(Role::Operator, *k)),
			Some(kind) => original
				.operations
				.as_slice()
				.iter()
				.find(|row| row.kind == kind)
				.map(|row| row.handle),
		};
		if let Some(c) = existing {
			if !w
				.custody_recipe(c)
				.await?
				.is_some_and(|saved| same_authority(&saved, link))
			{
				return Err(Fault::Said(format!("different {id} authority already held")));
			}
			continue;
		}
		let change = Change::Grant(id, Sha256::digest(link.as_bytes()).into());
		if approved.is_some_and(|items| !items.contains(&change)) {
			return Err("operations changed during review".into());
		}
		missing.push(change);
		if approved.is_none() {
			continue;
		}
		let coordinate = if let Some(kind) = kind {
			let handle = Coordinate {
				role: Role::Operations,
				key: key()?,
			};
			replacement
				.operations
				.try_push(workspace::Operations {
					kind,
					handle,
					connection: None,
				})
				.map_err(|_| "operations full")?;
			handle
		} else {
			let operator = key()?;
			replacement.operators.try_push(operator).map_err(|_| "operators full")?;
			Coordinate::new(Role::Operator, operator)
		};
		imports.push(import(rt, coordinate, link).await.map_err(|e| e.during(id))?);
	}
	if !imports.is_empty() {
		w.prepare_operations(imports, original, replacement)
			.await?
			.submit()
			.await?;
	}
	Ok(missing)
}

/// Use the same live probe and idempotent custody acquisition as Your bots.
pub(super) async fn bot(rt: &Runtime, w: &Space, container: &str, approved: Option<&Change>) -> Result<Option<Change>> {
	use rooms_application::{agents::bot, live::following::Wanted};
	let link = docker(&["exec", container, "cat", "/bot-state/operator.link"])
		.await
		.map_err(|_| "No operator link. Check that this bot runs a shared agent and has attached to its session")?;
	let id = workspace::Bot::id_for(&link)?;
	let mut snap = w.snapshot().await?;
	let saved = snap.intent.bots.as_slice().iter().find(|row| row.id == id);
	if let Some(row) = saved
		&& w.custody_recipe(row.coordinate()).await?.as_deref() != Some(&link)
	{
		return Err("saved operator link differs".into());
	}
	let change = Change::Control(Some(Sha256::digest(link.as_bytes()).into()));
	if saved.is_none() {
		let Some(allowed) = approved else {
			return Ok(Some(change));
		};
		if allowed != &change && *allowed != Change::Control(None) {
			return Err("bot authority changed".into());
		}
	}
	// A saved link can outlive the object that answered it.
	let wanted = Wanted::new(bot::KIND, &link, "brief").map_err(|_| "invalid operator link")?;
	let hold = w.live_following(&wanted).await?;
	if hold.probe().await?.is_some() {
		return Err("the operator link is not answering".into());
	}
	if saved.is_some() {
		return Ok(None);
	}
	let row = workspace::Bot { id, link: key()? };
	let authority = import(rt, row.coordinate(), &link).await?;
	snap.intent.bots.try_push(row).map_err(|_| "saved bots full")?;
	w.prepare_acquisition(snap.revision, vec![authority], &[], &snap.intent)?
		.submit()
		.await?;
	Ok(Some(change))
}

// A durable directory key and its swiss number survive a change of route.
// Never discard routing data on a transport without that identity.
fn same_authority(saved: &str, current: &str) -> bool {
	if saved == current {
		return true;
	}
	let parse = |s: &str| glowcap::parse_sturdyref(s, CaptpVersion::V1_0);
	let (Ok(a), Ok(b)) = (parse(saved), parse(current)) else {
		return false;
	};
	a.locator.transport == "id"
		&& b.locator.transport == "id"
		&& a.locator.designator == b.locator.designator
		&& a.swissnum == b.swissnum
}

#[cfg(test)]
mod tests {
	use super::*;
	#[test]
	fn only_route_hints_may_change_when_the_directory_restarts() {
		let id = "a".repeat(64);
		let link = format!("ocapn://{id}.id/s/YQ?via=ocapn%3A%2F%2Fone.tcp");
		let moved = link.replace("one.tcp", "two.tcp");
		assert!(same_authority(&link, &moved));
		assert!(!same_authority(&link, &moved.replace("YQ", "Yg")));
		assert!(!same_authority(&link, &moved.replace(&id, &"b".repeat(64))));
		assert!(!same_authority(&link, &moved.replace(".id/", ".tcp/")));
	}
}
