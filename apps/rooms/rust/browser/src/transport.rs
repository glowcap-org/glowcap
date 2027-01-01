//! Browser Runtime composition for the Rooms web front. The deployment owns
//! forwarding authority. Locator-authored relay routes stay with the relay
//! transport, and the directory owner selects WebRTC signaling.
use crate::{ice, signaling};
use glowcap::{Connector, DialOrigin, Host, Locator, Runtime, RuntimeConfig, browser};
use rooms_application::web::relay;
use rooms_glowcap::client::{Deadline, Tasks, directory::signaling::Route};
use std::{cell::RefCell, collections::BTreeMap, io, rc::Rc, time::Duration};
use web_sys::Url;

/// A trusted Rooms web deployment. In particular, its host iroh handshake
/// authenticates the remote node before forwarding opaque bytes to this page.
/// Never construct this from a peer-supplied locator hint. The page builds it
/// from the Rooms server in use: the one this device chose, else the one that
/// served the page.
///
/// Its routes sit under `base`, a URL ending in `/`: the base the page's files
/// are served from, or the base of a Rooms server this device chose. A page
/// from a static host with none chosen has no front: only an address that
/// carries its own WebSocket route dials, and nothing reaches this browser
/// through a relay.
#[derive(Clone)]
pub struct WebFront {
	/// The WebSocket this front dials through: `relay` under the server's base.
	relay: String,
	/// The WebSocket a browser registers at to be reached: `register`, beside
	/// `relay` under the same base.
	register: String,
	/// The ICE policy for WebRTC direct messages: `ice` under the same base,
	/// read over HTTP.
	ice: String,
}
impl WebFront {
	pub fn new(base: &str) -> Result<Self, io::Error> {
		if !Url::new(base).is_ok_and(|base| base.pathname().ends_with('/')) {
			return Err(invalid("Rooms relay base must be a URL ending in /"));
		}
		// Resolving a relative path drops the base's query and fragment.
		let url = Url::new_with_base("relay", base).map_err(|_| invalid("Rooms relay URL is invalid"))?;
		let scheme = match url.protocol().as_str() {
			"http:" => "ws:",
			"https:" => "wss:",
			_ => return Err(invalid("Rooms web forwarding requires an HTTP or HTTPS relay")),
		};
		if !url.username().is_empty() || !url.password().is_empty() {
			return Err(invalid("Rooms web forwarding does not accept URL credentials"));
		}
		url.set_protocol(scheme);
		// Both sit under the base beside `relay`, so a base this constructor
		// accepted resolves them, and no reader of them can fail.
		let register = Url::new_with_base("register", &url.href())
			.map_err(|_| invalid("Rooms relay URL is invalid"))?
			.href();
		let ice = Url::new_with_base("ice", base)
			.map_err(|_| invalid("Rooms server URL is invalid"))?
			.href();
		Ok(Self {
			relay: url.href(),
			register,
			ice,
		})
	}
	pub(crate) fn ice(&self) -> &str {
		&self.ice
	}
	pub(crate) fn relay_route(&self, host: &Host) -> glowcap::Result<(Locator, String)> {
		let locator = Locator::bare(glowcap::TRANSPORT_NOISE_RELAY, &host.sealed_designator()?)
			.with_hint("rendezvous-relay", glowcap::HintValue::String(self.relay.clone()));
		Ok((locator, self.register.clone()))
	}
	fn relay_target(&self, target: &str) -> String {
		// The full locator carries profile and routing hints. The front's
		// admission policy is the authority for which host targets it serves.
		let encoded: String = js_sys::encode_uri_component(target).into();
		format!("{}?target={encoded}", self.relay)
	}
}

/// How this browser, with no Rooms server, reaches an address or a link.
pub(crate) struct Doors {
	/// The relay of the first door this browser opens by itself, or `None`
	/// when the address names none it can open.
	pub relay: Option<String>,
	/// Whether any door needs a Rooms server, which every transport outside
	/// the relay profiles does.
	pub through_server: bool,
}

/// The doors of a typed directory address, as this browser would take them,
/// or `None` for text that is not one.
pub(crate) fn browser_doors(address: &str) -> rooms_glowcap::routes::Result<Option<Doors>> {
	Ok(rooms_glowcap::routes::directory_doors(address)?.map(|doors| Doors::taken(&doors)))
}

/// The doors of a pasted capability link, as this browser would take them, or
/// `None` for text that is not one.
pub(crate) fn browser_capability_doors(link: &str) -> rooms_glowcap::routes::Result<Option<Doors>> {
	Ok(rooms_glowcap::routes::capability_doors(link)?.map(|doors| Doors::taken(&doors)))
}

impl Doors {
	/// How this browser takes `doors`. A relay door whose relay the dial would
	/// refuse is not one this browser can open.
	fn taken(doors: &[Locator]) -> Self {
		let mut seen = Doors {
			relay: None,
			through_server: false,
		};
		for door in doors {
			if !browser::relay::TRANSPORTS.contains(&door.transport.as_str()) {
				seen.through_server = true;
			} else if seen.relay.is_none() {
				seen.relay = browser::relay::relay_url(door).ok();
			}
		}
		seen
	}
}

/// The browser's deployment lacks the forwarding authority this operation needs.
const NO_SERVER: &str = "no server is chosen and none sent this page";
pub(crate) fn no_server() -> rooms_runtime::Error {
	rooms_runtime::Error::coded(rooms_application::failure::FailureCode::NoServer, NO_SERVER)
}

const FORWARDED_TRANSPORTS: &[&str] = &[
	glowcap::TRANSPORT_TCP,
	glowcap::TRANSPORT_CLEAR_KEYED_TCP,
	glowcap::TRANSPORT_NOISE_TCP,
	glowcap::TRANSPORT_IROH,
	glowcap::TRANSPORT_ONION,
];

enum Forwarding<'a> {
	Direct(&'a str),
	Forwarded,
}

/// Validate byte-channel advice before considering the deployment's front.
fn route(locator: &Locator) -> Result<Forwarding<'_>, io::Error> {
	if let Some(advice) = locator.hints.get(rooms_application::web::channel::HINT) {
		if locator.transport != glowcap::TRANSPORT_TCP {
			return Err(invalid("WebSocket byte-channel advice requires cleartext TCP"));
		}
		let glowcap::HintValue::String(endpoint) = advice else {
			return Err(invalid("WebSocket byte-channel advice must be a URL string"));
		};
		rooms_application::web::channel::endpoint(endpoint).map_err(invalid)?;
		return Ok(Forwarding::Direct(endpoint));
	}
	Ok(Forwarding::Forwarded)
}

pub(crate) fn requires_front(uri: &str) -> glowcap::Result<bool> {
	let target = glowcap::parse_sturdyref(uri, glowcap::CaptpVersion::V1_0)?;
	let doors = rooms_glowcap::routes::doors(&target.locator);
	for door in &doors {
		if !FORWARDED_TRANSPORTS.contains(&door.transport.as_str()) || matches!(route(door)?, Forwarding::Direct(_)) {
			return Ok(false);
		}
	}
	Ok(!doors.is_empty())
}

/// Prevent opening a forwarded route while a local membership needs a
/// directory's sealed connection. The counts carry no Host or session.
#[derive(Clone, Default)]
pub(crate) struct SealedDirectories(Rc<RefCell<BTreeMap<String, usize>>>);

impl SealedDirectories {
	pub(crate) fn hold(&self, key: String) -> SealedDirectory {
		*self.0.borrow_mut().entry(key.clone()).or_default() += 1;
		SealedDirectory {
			replacing: self.clone(),
			key,
		}
	}

	fn contains(&self, key: &str) -> bool {
		self.0.borrow().contains_key(key)
	}
}

pub(crate) struct SealedDirectory {
	replacing: SealedDirectories,
	key: String,
}

impl Drop for SealedDirectory {
	fn drop(&mut self) {
		let mut held = self.replacing.0.borrow_mut();
		if let Some(count) = held.get_mut(&self.key) {
			*count -= 1;
			if *count == 0 {
				held.remove(&self.key);
			}
		}
	}
}

fn connector(front: Option<WebFront>, replacing: SealedDirectories) -> glowcap::Result<Connector> {
	Connector::new(FORWARDED_TRANSPORTS, move |host, locator, origin, options, timeout| {
		let endpoint = route(locator)
			.map_err(glowcap::Error::from)
			.and_then(|route| match route {
				Forwarding::Direct(endpoint) => Ok(endpoint.to_owned()),
				Forwarding::Forwarded => {
					let front = front
						.as_ref()
						.ok_or_else(|| glowcap::Error::transport_unavailable(NO_SERVER))?;
					target(front, locator).map_err(glowcap::Error::from)
				}
			});
		let iroh = locator.transport == glowcap::TRANSPORT_IROH;
		let replacing = replacing.clone();
		Box::pin(async move {
			if iroh && replacing.contains(&locator.designator) {
				return Err(sealed_directories());
			}
			if options.is_some() {
				return Err(invalid("Rooms web forwarding has no per-operation byte options").into());
			}
			let timeout = timeout
				.filter(|budget| !budget.is_zero())
				.ok_or_else(|| invalid("Rooms web forwarding requires a finite handshake budget"))?;
			let timeout = if iroh {
				timeout
					.checked_add(Duration::from_millis(relay::IROH_DIAL_TIMEOUT_MS.into()))
					.ok_or_else(|| invalid("Rooms web forwarding deadline overflow"))?
			} else {
				timeout
			};
			let channel = browser::open_websocket(&endpoint?)?;
			// Only the explicitly trusted front's iroh QUIC leg proves a key.
			// Onion names an address; TCP and relay bytes supply no such proof.
			origin
				.dial_channel(
					&host,
					locator,
					channel,
					Some(timeout),
					iroh.then_some(locator.designator.as_str()),
				)
				.await
		})
	})
}

fn sealed_directories() -> glowcap::Error {
	glowcap::Error::transport_unavailable("This directory needs its sealed relay")
}

fn target(front: &WebFront, locator: &Locator) -> Result<String, io::Error> {
	let target = glowcap::format_locator_uri(locator).map_err(io::Error::other)?;
	if target.len() > relay::MAX_TARGET_BYTES {
		return Err(invalid("Rooms web forwarding target exceeds its byte limit"));
	}
	Ok(front.relay_target(&target))
}

/// Create the page's one Runtime around its already selected Host identity.
/// Directory selection reads the application's held clients. ICE remains an
/// application-owned resource whose close is observed at page retirement.
pub(crate) async fn open<D, F>(
	host: &Host,
	front: Option<WebFront>,
	replacing: SealedDirectories,
	select: F,
	ice: ice::Source,
) -> glowcap::Result<Runtime>
where
	D: Deadline + Tasks + Clone + 'static,
	F: Fn(&glowcap::Locator, &DialOrigin) -> Result<Route<D>, rooms_runtime::Error> + 'static,
{
	let connectors = [
		connector(front, replacing)?,
		browser::relay::connector()?,
		signaling::connector(select, ice)?,
	];
	Runtime::open(RuntimeConfig::connectors(connectors).adopt_host(host)).await
}

/// Compose the same connectors for proofs that own their directory sessions.
#[cfg(feature = "test-support")]
pub async fn open_for_proof<D, F>(
	host: &Host,
	front: Option<WebFront>,
	select: F,
	ice: ice::Source,
) -> glowcap::Result<Runtime>
where
	D: Deadline + Tasks + Clone + 'static,
	F: Fn(&Locator, &DialOrigin) -> Result<Route<D>, rooms_runtime::Error> + 'static,
{
	open(host, front, SealedDirectories::default(), select, ice).await
}

fn invalid(reason: &str) -> io::Error {
	io::Error::new(io::ErrorKind::InvalidInput, reason)
}
