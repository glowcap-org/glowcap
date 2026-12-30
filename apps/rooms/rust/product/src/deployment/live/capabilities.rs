//! Import only the deployment's boot authorities. The timeline listener
//! binds the directory's loopback device, outside the session's network.
use super::*;
use rooms_application::server::operations::{
	Kind,
	bundle::{Draft, Invalid},
};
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
/// The links in the directory's printed list. A directory that holds none is
/// an empty set here, so the plan names the link it needed.
fn links(printed: &str) -> Result<Draft> {
	match Draft::parse(printed, true) {
		Err(Invalid::NothingPasted) => Ok(Draft::default()),
		parsed => parsed.map_err(|error| Fault::Said(format!("Cannot read the directory's links. {error}"))),
	}
}
// One directory read per survey or apply. Nothing here is serialized into
// a public plan. Approval binds the exact link through its digest.
#[derive(Default)]
pub(super) struct Inventory(tokio::sync::OnceCell<Draft>);
impl Inventory {
	pub async fn operation(
		&self,
		rt: &Runtime,
		provider: &impl Connections,
		shared: &Shared,
		recipient: Option<&Space>,
		id: &str,
		approved: Option<&Change>,
	) -> Result<Option<Change>> {
		let bundle = self
			.0
			.get_or_try_init(|| async {
				let text = provider.capabilities(&shared.directory).await?;
				links(&text)
			})
			.await?;
		let (cap, link) = bundle.entries().find(|(cap, _)| cap.id == id).ok_or_else(|| {
			Fault::Said(format!(
				"The directory has no {id} link to grant. Run rooms capabilities on the directory to see why."
			))
		})?;
		if cap.kind == Kind::Trace && link.starts_with("ocapn://127.0.0.1%3A") {
			return Err(Fault::Said("The trace listener is local to the directory".into()));
		}
		let change = Change::Grant(cap.id, Sha256::digest(link.as_bytes()).into());
		let Some(w) = recipient else {
			return Ok(Some(change));
		};
		let snap = w.snapshot().await?;
		let original = OperationsSelection::from_intent(&snap.intent)?;
		if let Some(c) = original.selected(cap.kind) {
			let saved = w
				.custody_recipe(c)
				.await?
				.ok_or_else(|| Fault::Said(format!("Cannot verify the saved {id} link")))?;
			if !rooms_glowcap::routes::same_publication(&saved, link)? {
				return Err(Fault::Said(format!("different {id} authority already held")));
			}
			return Ok(None);
		}
		if let Some(allowed) = approved {
			if allowed != &change {
				return Err("operation changed during review".into());
			}
			let mut replacement = original.clone();
			let coordinate = replacement.select(cap.kind, key()?)?;
			let authority = import(rt, coordinate, link).await.map_err(|e| e.during(cap.id))?;
			w.prepare_operations(vec![authority], original, replacement)
				.await?
				.submit()
				.await?;
		}
		Ok(Some(change))
	}
}

/// Use the same live probe and idempotent custody acquisition as Your bots.
pub(super) async fn bot(
	rt: &Runtime,
	recipient: Option<&Space>,
	link: &str,
	approved: Option<&Change>,
) -> Result<Option<Change>> {
	use rooms_application::{agents::bot, live::following::Wanted};
	let change = Change::Control(Some(Sha256::digest(link.as_bytes()).into()));
	let Some(w) = recipient else {
		return Ok(Some(change));
	};
	let id = workspace::Bot::id_for(link)?;
	let mut snap = w.snapshot().await?;
	let saved = snap.intent.bots.as_slice().iter().find(|row| row.id == id);
	if let Some(row) = saved
		&& w.custody_recipe(row.coordinate()).await?.as_deref() != Some(link)
	{
		return Err("saved operator link differs".into());
	}

	if saved.is_none() {
		let Some(allowed) = approved else {
			return Ok(Some(change));
		};
		if allowed != &change {
			return Err("bot authority changed".into());
		}
	}
	// A saved link can outlive the object that answered it.
	let wanted = Wanted::new(bot::KIND, link, "brief").map_err(|_| "invalid operator link")?;
	let hold = w.live_following(&wanted).await?;
	if hold.probe().await?.is_some() {
		return Err("the operator link is not answering".into());
	}
	if saved.is_some() {
		return Ok(None);
	}
	let row = workspace::Bot { id, link: key()? };
	let authority = import(rt, row.coordinate(), link).await?;
	snap.intent.bots.try_push(row).map_err(|_| "saved bots full")?;
	w.prepare_acquisition(snap.revision, vec![authority], &[], &snap.intent)?
		.submit()
		.await?;
	Ok(Some(change))
}

#[cfg(test)]
mod tests {
	use super::*;

	#[test]
	fn a_directory_without_links_reads_as_none_and_an_unreadable_list_says_why() {
		let none = links("ROOMS-OPERATOR (not created)\nROOMS-TRACE (not running)\n").unwrap();
		assert_eq!(none.entries().len(), 0);
		let refused = links("ROOMS-UNKNOWN ocapn://directory.id/s/one").unwrap_err();
		assert_eq!(
			refused.to_string(),
			"Cannot read the directory's links. The capability set contains an unknown label: ROOMS-UNKNOWN."
		);
	}
}
