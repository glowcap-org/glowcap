//! Browser directory entry over a route that can prove the browser's key.
use super::{
	Environment, Result, RuntimeError,
	transport::{SealedDirectories, SealedDirectory},
};
use glowcap::{CaptpVersion, Host, PendingWork, Ref, Session, TRANSPORT_IROH, TRANSPORT_NOISE_RELAY};

/// Preserve an exact capability's Swiss number. For a local browser, a
/// directory with a sealed relay door should use it for room membership.
pub(super) fn recipe(route: &str, local: bool) -> Result<String> {
	let uri = rooms_glowcap::routes::directory_recipe(route).map_err(RuntimeError::from)?;
	if !local {
		return Ok(uri);
	}
	let link = glowcap::parse_sturdyref(&uri, CaptpVersion::V1_0).map_err(RuntimeError::from)?;
	Ok(rooms_glowcap::routes::browser_directory_reference(&link)
		.map_err(RuntimeError::from)?
		.unwrap_or(uri))
}

impl Environment {
	pub(super) async fn enliven_directory(&self, uri: &str) -> Result<Ref> {
		let key = sealed_key(uri)?;
		let reference = self.enliven(uri).await?;
		match key {
			Some(key) => sealed_connection(&self.runtime.host(), &self.sealed_directories, uri, key, reference)
				.await
				.map(|(reference, _)| reference),
			None => Ok(reference),
		}
	}
}

/// Keep the directory's carrier throughout the lifetime of an admitted
/// membership, including the registration or room entry in flight.
pub(super) async fn restore(
	host: Host,
	replacing: SealedDirectories,
	reference: Ref,
	uri: Option<String>,
) -> Result<Option<SealedDirectory>> {
	if let Some(uri) = uri
		&& let Some(key) = sealed_key(&uri)?
	{
		return sealed_connection(&host, &replacing, &uri, key, reference)
			.await
			.map(|(_, held)| Some(held));
	}
	Ok(None)
}

fn sealed_key(uri: &str) -> Result<Option<String>> {
	let link = glowcap::parse_sturdyref(uri, CaptpVersion::V1_0).map_err(RuntimeError::from)?;
	if link.locator.transport != TRANSPORT_NOISE_RELAY {
		return Ok(None);
	}
	glowcap::browser::relay::relay_url(&link.locator).map_err(RuntimeError::from)?;
	Ok(Some(link.locator.designator))
}

async fn sealed_connection(
	host: &Host,
	replacing: &SealedDirectories,
	uri: &str,
	key: String,
	reference: Ref,
) -> Result<(Ref, SealedDirectory)> {
	let held = replacing.hold(key.clone());
	let Some(forward) = forwarded_exporter(host, &reference, &key)? else {
		return Ok((reference, held));
	};
	drop(reference);
	// The Host keeps one authenticated connection per peer. This change
	// retires that peer's forward and lets its readers recover normally.
	forward.close(PendingWork::Cancel).await.map_err(RuntimeError::from)?;
	let reference = host.enliven(uri).await.map_err(RuntimeError::from)?;
	if forwarded_exporter(host, &reference, &key)?.is_some() {
		return Err(RuntimeError::busy(
			"This directory is still reaching the browser through its forwarder",
		));
	}
	Ok((reference, held))
}

fn forwarded_exporter(host: &Host, target: &Ref, key: &str) -> Result<Option<Session>> {
	let Some(session) = host.reference_session(target).map_err(RuntimeError::from)? else {
		return Ok(None);
	};
	if session.transport_name().map_err(RuntimeError::from)? != TRANSPORT_IROH {
		return Ok(None);
	}
	let partner = session.partner_identity().map_err(RuntimeError::from)?;
	if !partner.durable_identity_authenticated() || partner.designator != key {
		return Err(RuntimeError::invalid(
			"The directory's forwarded connection does not prove its key",
		));
	}
	Ok(Some(session))
}
