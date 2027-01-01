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
			Some(key) => sealed_connection(self.runtime.host(), &self.sealed_directories, uri, key, reference)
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

/// The Host key of the directory a sealed relay link names. The link's
/// designator is the sealed name, and a forwarded iroh session to the same
/// directory proves only the key that name starts with.
fn sealed_key(uri: &str) -> Result<Option<String>> {
	let link = glowcap::parse_sturdyref(uri, CaptpVersion::V1_0).map_err(RuntimeError::from)?;
	if link.locator.transport != TRANSPORT_NOISE_RELAY {
		return Ok(None);
	}
	glowcap::browser::relay::relay_url(&link.locator).map_err(RuntimeError::from)?;
	rooms_glowcap::routes::host_key(&link.locator)
		.map(|key| Some(key.to_owned()))
		.ok_or_else(|| RuntimeError::invalid("The directory's sealed relay link does not name a sealed key"))
}

async fn sealed_connection(
	host: &Host,
	replacing: &SealedDirectories,
	uri: &str,
	key: String,
	reference: Ref,
) -> Result<(Ref, SealedDirectory)> {
	let held = replacing.hold(key.clone());
	if let Some(forward) = forwarded(host, uri, &key).await? {
		// The directory knows one member per connection. This change retires
		// the forward and lets its readers recover over the sealed relay.
		forward.close(PendingWork::Cancel).await.map_err(RuntimeError::from)?;
	}
	Ok((reference, held))
}

/// The forwarded iroh session to the directory whose Host key is `key`, when
/// one is open. The Host knows that session by the key and the sealed relay
/// by the sealed name, so a sealed dial opens beside it (ADR-0082). Asked for
/// the key over iroh, the Host answers from the forward while it lives and
/// from the sealed relay after. The held key refuses a new forward, which a
/// Host that cannot answer from a session reports as no route.
async fn forwarded(host: &Host, uri: &str, key: &str) -> Result<Option<Session>> {
	let link = glowcap::parse_sturdyref(uri, CaptpVersion::V1_0).map_err(RuntimeError::from)?;
	let door = glowcap::Locator::bare(TRANSPORT_IROH, key);
	let forwarded = glowcap::format_sturdyref(&door, &link.swissnum, CaptpVersion::V1_0).map_err(RuntimeError::from)?;
	let reference = match host.enliven(&forwarded).await {
		Ok(reference) => reference,
		Err(error) if error.cause() == glowcap::RouteFailure::TransportUnavailable.cause().with_fetch() => {
			return Ok(None);
		}
		Err(error) => return Err(RuntimeError::from(error)),
	};
	let Some(session) = host.reference_session(&reference).map_err(RuntimeError::from)? else {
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
