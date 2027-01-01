//! Rooms' stable peer authority over the binding's existing locator grammar.
use glowcap::{
	CaptpVersion, HINT_ALT_LOCATORS, HINT_VIA, HintValue, HintWireForm, Locator, TRANSPORT_CLEAR_KEYED_RELAY,
	TRANSPORT_CLEAR_KEYED_TCP, TRANSPORT_ID, TRANSPORT_IROH, TRANSPORT_NOISE_RELAY, TRANSPORT_NOISE_TCP,
	TRANSPORT_ONION, TRANSPORT_TCP, TRANSPORT_WEBRTC,
};

/// Route inspection keeps the binding's detailed diagnostic off every success
/// stack frame. Invalid input is ordinary absence. Exceptional ABI/resource
/// failures pay one allocation to retain that diagnostic intact.
pub type Result<T> = std::result::Result<T, Box<glowcap::Error>>;

/// Explicit acquisition of the public directory entry, or the exact supplied
/// capability. Formatting supplies a recipe only. The Host must still fetch it.
pub fn directory_recipe(route: &str) -> glowcap::Result<String> {
	match glowcap::parse_sturdyref(route, CaptpVersion::V1_0) {
		Ok(_) => return Ok(route.to_owned()),
		Err(error) if error.kind() == glowcap::ErrorKind::InvalidArgument => {}
		Err(error) => return Err(error),
	}
	let locator = directory_locator(route)?;
	glowcap::format_sturdyref(
		&locator,
		rooms_application::directory::NAME.as_bytes(),
		CaptpVersion::V1_0,
	)
}

fn directory_locator(value: &str) -> glowcap::Result<Locator> {
	if value.contains("://") {
		glowcap::parse_locator(value)
	} else {
		glowcap::designator_host_port(value).map(|(host, port)| glowcap::tcp::locator(&host, port))
	}
}

/// Application-facing address facts. Inspection uses the substrate's locator
/// parser without creating a Host. None of these strings conveys a live grant.
pub struct Address {
	pub authority: String,
	pub address: String,
	pub transport: String,
	pub designator: String,
}
impl Address {
	pub fn directory(value: &str) -> Result<Option<Self>> {
		let locator = input(directory_locator(value))?;
		locator.map(Self::from_locator).transpose()
	}
	pub fn capability(value: &str) -> Result<Option<Self>> {
		capability_link(value)?
			.map(|link| Self::from_locator(link.locator))
			.transpose()
	}
	fn from_locator(locator: Locator) -> Result<Self> {
		let authority = peer_uri(&locator)?;
		let address = if locator.transport == TRANSPORT_TCP {
			locator.designator.clone()
		} else {
			glowcap::format_locator_uri(&locator)?
		};
		Ok(Self {
			authority,
			address,
			transport: locator.transport,
			designator: locator.designator,
		})
	}
}
/// A Rooms v1.0 capability the text names, or `None` for text that is not one.
/// A link with no swiss number names an address, not a capability.
pub(crate) fn capability_link(value: &str) -> Result<Option<glowcap::SturdyRef>> {
	Ok(input(glowcap::parse_sturdyref(value, CaptpVersion::V1_0))?.filter(|link| !link.swissnum.is_empty()))
}
// Only a typed grammar refusal is ordinary invalid input. Resource and ABI
// failures must reach the caller rather than asking it to retry a valid address.
fn input<T>(result: glowcap::Result<T>) -> Result<Option<T>> {
	match result {
		Ok(value) => Ok(Some(value)),
		Err(error) if error.kind() == glowcap::ErrorKind::InvalidArgument => Ok(None),
		Err(error) => Err(Box::new(error)),
	}
}

/// The transports that prove a Host's key, in the order a route names them.
const ROUTE_ORDER: [&str; 4] = [
	TRANSPORT_WEBRTC,
	TRANSPORT_IROH,
	TRANSPORT_NOISE_RELAY,
	TRANSPORT_NOISE_TCP,
];
/// The weak fallbacks for peers that do not speak the route vocabulary.
const FALLBACK_ORDER: [&str; 4] = [
	TRANSPORT_ONION,
	TRANSPORT_TCP,
	TRANSPORT_CLEAR_KEYED_TCP,
	TRANSPORT_CLEAR_KEYED_RELAY,
];

/// The Host key a key-proving `route` names. A sealed route's designator is
/// the key followed by the fingerprint of an ML-DSA-87 key, so its first 64
/// characters are the key (ADR-0082). Every other proving route names the key
/// itself. `None` is a sealed route whose designator is not a sealed name.
pub fn host_key(route: &Locator) -> Option<&str> {
	if matches!(route.transport.as_str(), TRANSPORT_NOISE_TCP | TRANSPORT_NOISE_RELAY) {
		return (route.designator.len() == 128)
			.then(|| route.designator.get(..64))
			.flatten();
	}
	Some(&route.designator)
}

/// Whether a session that proved the durable name `proved` holds the name
/// `claimed`. A sealed name also proves the 64-character key it starts with,
/// and a key alone never proves a sealed name, whose fingerprint only a
/// sealed handshake shows (ADR-0082).
pub fn name_proves(proved: &str, claimed: &str) -> bool {
	proved == claimed || (proved.len() == 128 && claimed.len() == 64 && proved.starts_with(claimed))
}

/// The Host key the durable name `proved` proves: a sealed name's first 64
/// characters, and any other name whole. Rooms knows a member by this key, so
/// one member holds one nick and one direct line whichever door they came by.
pub fn proved_key(proved: &str) -> &str {
	match proved.len() {
		128 => proved.get(..64).unwrap_or(proved),
		_ => proved,
	}
}

/// The Host key the far end of `session` proved, or none when its connection
/// proves none.
pub fn proved_host(session: &glowcap::Session) -> glowcap::Result<Option<String>> {
	let identity = session.partner_identity()?;
	let proved = identity.durable_identity_authenticated() && !identity.designator.is_empty();
	Ok(proved.then(|| proved_key(&identity.designator).to_owned()))
}

/// Compose the identity-first location a Rooms host may advertise from every
/// listener it holds. Key-proving listeners whose designator is the host key
/// establish the identity. Baseline listeners remain weak fallbacks. One
/// proving route without added reachability stays a concrete locator, so
/// `None` says to advertise the caller's own listener.
pub fn identity_route(host_key_text: &str, locators: &[String]) -> Option<Locator> {
	let mut by_transport = std::collections::BTreeMap::new();
	for value in locators {
		let Some(route) = locator(value) else {
			continue;
		};
		let strong = ROUTE_ORDER.contains(&route.transport.as_str());
		let weak = FALLBACK_ORDER.contains(&route.transport.as_str());
		if !strong && !weak {
			continue;
		}
		if strong && host_key(&route) != Some(host_key_text) {
			continue;
		}
		by_transport.insert(route.transport.clone(), route);
	}
	let uris = |order: &[&str]| -> Vec<String> {
		order
			.iter()
			.filter_map(|transport| by_transport.get(*transport))
			.filter_map(|route| glowcap::format_locator_uri(route).ok())
			.collect()
	};
	let routes = uris(&ROUTE_ORDER);
	let fallbacks = uris(&FALLBACK_ORDER);
	if routes.is_empty() || routes.len() + fallbacks.len() < 2 {
		return None;
	}
	let mut hints = std::collections::BTreeMap::new();
	hints.insert(HINT_VIA.to_string(), HintValue::String(routes.join("|")));
	if !fallbacks.is_empty() {
		hints.insert(HINT_ALT_LOCATORS.to_string(), HintValue::String(fallbacks.join("|")));
	}
	Some(Locator {
		transport: TRANSPORT_ID.to_string(),
		designator: host_key_text.to_string(),
		hints,
		hint_wire_form: HintWireForm::Map,
	})
}
/// The doors of a typed directory address, in the order a dial tries them,
/// or `None` for text that is not a directory address.
pub fn directory_doors(value: &str) -> Result<Option<Vec<Locator>>> {
	Ok(input(directory_locator(value))?.map(|location| doors(&location)))
}

/// A browser joining the directory advertised by its web front uses its
/// sealed relay door when one proves the same key. An iroh byte forward
/// proves the front's QUIC endpoint to the directory, rather than the page.
pub fn browser_directory(value: &str) -> Result<Option<String>> {
	let Some(location) = input(directory_locator(value))? else {
		return Ok(None);
	};
	if let Some(door) = browser_door(&location) {
		return Ok(Some(glowcap::format_locator_uri(&door)?));
	}
	Ok(Some(value.to_owned()))
}

fn browser_door(location: &Locator) -> Option<Locator> {
	if location.transport != TRANSPORT_ID {
		return None;
	}
	location
		.string_hint(HINT_VIA)
		.ok()
		.flatten()?
		.split('|')
		.filter_map(|uri| glowcap::parse_locator(uri).ok())
		.find(|door| door.transport == TRANSPORT_NOISE_RELAY && host_key(door) == Some(location.designator.as_str()))
}

/// A pasted directory capability keeps its Swiss number when the browser
/// selects the sealed door of the same exporter.
pub fn browser_directory_reference(link: &glowcap::SturdyRef) -> glowcap::Result<Option<String>> {
	browser_door(&link.locator)
		.map(|door| glowcap::format_sturdyref(&door, &link.swissnum, CaptpVersion::V1_0))
		.transpose()
}

/// The doors of a Rooms v1.0 capability's address, in the order a dial tries
/// them, or `None` for text that is not a capability.
pub fn capability_doors(value: &str) -> Result<Option<Vec<Locator>>> {
	Ok(capability_link(value)?.map(|link| doors(&link.locator)))
}
/// The concrete locators an advertised location names: the location itself,
/// or every `via` route and `alt-locators` door of an identity route. A
/// reader that must recognize its own addresses in a dial target reads this
/// instead of the route's transport.
pub fn doors(location: &Locator) -> Vec<Locator> {
	if location.transport != TRANSPORT_ID {
		return vec![location.clone()];
	}
	[HINT_VIA, HINT_ALT_LOCATORS]
		.iter()
		.filter_map(|hint| match location.hints.get(*hint) {
			Some(HintValue::String(list)) => Some(list),
			_ => None,
		})
		.flat_map(|list| list.split('|'))
		.filter_map(|uri| glowcap::parse_locator(uri).ok())
		.collect()
}
/// Publication identity carried by a Rooms authority. Fatal UTF-8 decoding
/// matches the document contract, including stripping a leading BOM.
pub fn authority_token(value: &str) -> Result<Option<String>> {
	let Some(link) = input(glowcap::parse_sturdyref(value, CaptpVersion::V1_0))? else {
		return Ok(None);
	};
	let Ok(mut token) = String::from_utf8(link.swissnum) else {
		return Ok(None);
	};
	if token.starts_with('\u{feff}') {
		token.drain(..'\u{feff}'.len_utf8());
	}
	Ok((!token.is_empty()).then_some(token))
}

pub fn locator(value: &str) -> Option<Locator> {
	if value.contains("://") {
		return glowcap::parse_locator(value).ok();
	}
	let (host, port) = glowcap::designator_host_port(value).ok()?;
	Some(glowcap::tcp::locator(&host, port))
}

/// Compare a saved grant with a fresh advertisement without changing custody.
/// Only key-proving routes can change. Keep the complete designator so an
/// unsealed key cannot stand in for a pinned sealed identity.
pub fn same_publication(saved: &str, current: &str) -> Result<bool> {
	if saved == current {
		return Ok(true);
	}
	let (Some(a), Some(b)) = (capability_link(saved)?, capability_link(current)?) else {
		return Ok(false);
	};
	let (Some(left), Some(right)) = (identity_key(&a.locator), identity_key(&b.locator)) else {
		return Ok(false);
	};
	Ok(left == right && a.locator.designator == b.locator.designator && a.swissnum == b.swissnum)
}

/// Whether two links name one server.
pub fn same_server(left: &str, right: &str) -> Result<bool> {
	let (Some(left), Some(right)) = (Address::capability(left)?, Address::capability(right)?) else {
		return Ok(false);
	};
	Ok(left.authority == right.authority)
}

fn identity_key(locator: &Locator) -> Option<&str> {
	if locator.transport == TRANSPORT_ID || ROUTE_ORDER.contains(&locator.transport.as_str()) {
		host_key(locator)
	} else {
		None
	}
}

/// Every transport that proves the Host key names the same peer, so its
/// authority is the key's identity route. A weak fallback keeps its own, and
/// so does a sealed route whose designator is not a sealed name, because it
/// proves no Host key.
fn peer_uri(locator: &Locator) -> Result<String> {
	let (transport, designator) = match identity_key(locator) {
		Some(key) => (TRANSPORT_ID, key),
		None => (locator.transport.as_str(), locator.designator.as_str()),
	};
	Ok(glowcap::format_peer_uri(transport, designator, &Default::default())?)
}

#[cfg(test)]
mod tests {
	#[test]
	fn a_saved_operation_survives_a_change_of_route_only_for_the_same_publication() {
		let key = "a".repeat(64);
		let id = format!("ocapn://{key}.id/s/YQ?via=ocapn%3A%2F%2Fone.tcp");
		let saved = format!("ocapn://{key}.iroh/s/YQ");
		let same = |a: &str, b: &str| super::same_publication(a, b).unwrap();
		assert!(same(&saved, &id));
		assert!(same(&id, &id.replace("one.tcp", "two.tcp")));
		assert!(!same(&saved, &id.replace("YQ", "Yg")));
		assert!(!same(&saved, &id.replace(&key, &"b".repeat(64))));
		for weak in super::FALLBACK_ORDER {
			let link = saved.replace("iroh", weak);
			assert!(same(&link, &link));
			assert!(!same(&link, &id));
			assert!(!same(&link, &format!("{link}?via=other")));
		}
		let sealed = format!("ocapn://{key}{}.noise-relay/s/YQ", "f".repeat(64));
		assert!(!same(&sealed, &id));
		assert!(!same(&sealed, &sealed.replace("ff", "ee")));
	}

	#[test]
	fn links_name_one_server_by_its_proven_key() {
		let key = "a".repeat(64);
		let link = format!("ocapn://{key}.iroh/s/YQ");
		let same = |right: &str| super::same_server(&link, right).unwrap();
		assert!(same(&format!("ocapn://{key}.id/s/Yg?via=ocapn%3A%2F%2Fone.tcp")));
		assert!(!same(&link.replace(&key, &"b".repeat(64))));
		assert!(!same("not a link"));
	}

	#[test]
	fn the_browser_prefers_the_announced_sealed_door_of_the_same_directory() {
		let key = "ab".repeat(32);
		let iroh = format!("ocapn://{key}.iroh");
		let sealed = format!("{key}{}", "ef".repeat(32));
		let relay = format!("ocapn://{sealed}.noise-relay?rendezvous-relay=wss%3A%2F%2Frooms.example%2Frelay");
		let location = super::identity_route(&key, &[iroh.clone(), relay.clone()]).unwrap();
		let name = glowcap::format_locator_uri(&location).unwrap();
		let selected = super::browser_directory(&name).unwrap().unwrap();
		assert_eq!(
			glowcap::parse_locator(&selected).unwrap(),
			glowcap::parse_locator(&relay).unwrap()
		);
		assert_eq!(
			super::Address::directory(&selected).unwrap().unwrap().authority,
			super::Address::directory(&name).unwrap().unwrap().authority
		);
		assert_eq!(super::browser_directory(&iroh).unwrap().as_deref(), Some(iroh.as_str()));

		let exact = glowcap::SturdyRef {
			locator: location.clone(),
			swissnum: b"directory-grant".to_vec(),
		};
		let selected = super::browser_directory_reference(&exact).unwrap().unwrap();
		let grant = glowcap::parse_sturdyref(&selected, glowcap::CaptpVersion::V1_0).unwrap();
		assert_eq!(grant.locator, glowcap::parse_locator(&relay).unwrap());
		assert_eq!(grant.swissnum, b"directory-grant");

		let mut foreign = location;
		let other_key = "cd".repeat(32);
		foreign.hints.insert(
			glowcap::HINT_VIA.into(),
			glowcap::HintValue::String(format!("{iroh}|{}", relay.replace(&key, &other_key))),
		);
		let name = glowcap::format_locator_uri(&foreign).unwrap();
		assert_eq!(super::browser_directory(&name).unwrap().as_deref(), Some(name.as_str()));
	}

	/// A browser's two doors both prove its key, so the Host races them.
	#[test]
	fn a_browser_races_webrtc_and_its_relay() {
		let key = "cd".repeat(32);
		let doors = [
			format!("ocapn://{key}.webrtc"),
			format!("ocapn://{key}{key}.noise-relay?rendezvous-relay=ws%3A%2F%2F127.0.0.1%3A8080%2Frelay"),
		];
		let route = super::identity_route(&key, &doors).expect("two proving doors make a route");
		assert_eq!(route.transport, glowcap::TRANSPORT_ID);
		assert_eq!(
			route.hints.get(glowcap::HINT_VIA),
			Some(&glowcap::HintValue::String(doors.join("|")))
		);
		assert!(!route.hints.contains_key(glowcap::HINT_ALT_LOCATORS));
	}
	#[test]
	fn an_identity_route_opens_back_into_its_doors() {
		let key = "ab".repeat(32);
		let listeners = [
			"127.0.0.1:9000".to_owned(),
			format!("ocapn://{key}{key}.noise-relay?rendezvous-relay=ws%3A%2F%2F127.0.0.1%3A8080%2Frelay"),
		];
		let route = super::identity_route(&key, &listeners).expect("two doors make a route");
		let doors = super::doors(&route);
		let transports: Vec<&str> = doors.iter().map(|door| door.transport.as_str()).collect();
		assert_eq!(transports, ["noise-relay", "tcp"]);
		assert_eq!(doors[1].designator, "127.0.0.1:9000");
		// A concrete location is its own one door.
		assert_eq!(super::doors(&doors[1]).len(), 1);
		// One listener is a concrete locator, not a route.
		assert!(super::identity_route(&key, &listeners[1..]).is_none());
		// A typed address opens into the same doors, and the shorthand is one TCP door.
		let typed = glowcap::format_locator_uri(&route).unwrap();
		assert_eq!(super::directory_doors(&typed).unwrap().unwrap().len(), 2);
		assert_eq!(
			super::directory_doors("127.0.0.1:9000").unwrap().unwrap()[0].transport,
			"tcp"
		);
		assert!(super::directory_doors("not an address").unwrap().is_none());
	}
	/// The route lists the host key's proving doors in dial order whatever
	/// order the listeners came in, and keeps a baseline door as a fallback.
	#[test]
	fn an_identity_route_orders_its_own_proving_doors_and_keeps_fallbacks_apart() {
		let key = "ab".repeat(32);
		let other = "cd".repeat(32);
		let sealed = format!("{key}{other}");
		let route = super::identity_route(
			&key,
			&[
				format!("ocapn://{other}.iroh"),
				format!("ocapn://{sealed}.noise-tcp?direct-addresses=127.0.0.1%3A9000"),
				format!("ocapn://{key}.iroh"),
				"127.0.0.1:9000".to_owned(),
				format!("ocapn://{sealed}.noise-relay?rendezvous-relay=ws%3A%2F%2F127.0.0.1%3A8080%2Frelay"),
				format!("ocapn://{key}.webrtc"),
			],
		)
		.expect("proving doors and a fallback make a route");
		assert_eq!(route.designator, key);
		let doors = super::doors(&route);
		let transports: Vec<&str> = doors.iter().map(|door| door.transport.as_str()).collect();
		assert_eq!(transports, ["webrtc", "iroh", "noise-relay", "noise-tcp", "tcp"]);
		assert!(doors[..2].iter().all(|door| door.designator == key));
		assert!(doors[2..4].iter().all(|door| door.designator == sealed));
		let Some(glowcap::HintValue::String(fallbacks)) = route.hints.get(glowcap::HINT_ALT_LOCATORS) else {
			panic!("the baseline door is not a fallback");
		};
		assert!(!fallbacks.contains('|') && fallbacks.ends_with(".tcp"), "{fallbacks}");
	}
	/// A route needs one door that proves the host key and a second door of
	/// either kind. Another key's door and a baseline door prove nothing.
	#[test]
	fn an_identity_route_needs_a_proving_door_and_a_second_door() {
		let key = "ab".repeat(32);
		let other = "cd".repeat(32);
		let proving = format!("ocapn://{key}.iroh");
		let baseline = "127.0.0.1:9000".to_owned();
		let route = super::identity_route(&key, &[proving.clone(), baseline.clone()])
			.expect("a proving door and a baseline door make a route");
		let transports: Vec<String> = super::doors(&route).into_iter().map(|door| door.transport).collect();
		assert_eq!(transports, ["iroh", "tcp"]);
		assert!(super::identity_route(&key, std::slice::from_ref(&proving)).is_none());
		assert!(
			super::identity_route(&key, &[proving.clone(), format!("ocapn://{other}{other}.noise-relay")]).is_none()
		);
		// A sealed door names the key by its first 64 characters, and the key
		// alone is not a sealed name.
		assert!(super::identity_route(&key, &[proving.clone(), format!("ocapn://{key}.noise-relay")]).is_none());
		assert!(super::identity_route(&key, &[proving, format!("ocapn://{key}{other}.noise-relay")]).is_some());
		assert!(super::identity_route(&key, &[baseline, format!("ocapn://{key}.clear-keyed-tcp")]).is_none());
	}
	#[test]
	fn a_sealed_name_proves_its_key_and_a_key_proves_no_sealed_name() {
		let key = "ab".repeat(32);
		let sealed = format!("{key}{}", "cd".repeat(32));
		assert!(super::name_proves(&key, &key));
		assert!(super::name_proves(&sealed, &sealed));
		assert!(super::name_proves(&sealed, &key));
		assert!(!super::name_proves(&key, &sealed));
		assert!(!super::name_proves(&sealed, &"cd".repeat(32)));
		assert_eq!(super::proved_key(&sealed), key);
		assert_eq!(super::proved_key(&key), key);
		assert!(!super::name_proves(&sealed, &format!("{key}{}", "ef".repeat(32))));
		let door = |transport: &str, designator: &str| glowcap::Locator::bare(transport, designator);
		assert_eq!(
			super::host_key(&door(glowcap::TRANSPORT_NOISE_RELAY, &sealed)),
			Some(key.as_str())
		);
		assert_eq!(super::host_key(&door(glowcap::TRANSPORT_NOISE_TCP, &key)), None);
		assert_eq!(
			super::host_key(&door(glowcap::TRANSPORT_WEBRTC, &key)),
			Some(key.as_str())
		);
	}
	/// A browser on Browser to browser lists a bare WebRTC door, and on
	/// Fastest an identity route. Both name the one key's authority.
	#[test]
	fn every_key_proving_door_names_the_identity_authority() {
		let key = "ef".repeat(32);
		let identity = format!("ocapn://{key}.id");
		let sealed = format!("{key}{}", "ab".repeat(32));
		for transport in ["id", "webrtc", "iroh", "noise-relay", "noise-tcp"] {
			let name = if transport.starts_with("noise-") { &sealed } else { &key };
			let address = super::Address::directory(&format!("ocapn://{name}.{transport}"))
				.unwrap()
				.unwrap();
			assert_eq!(address.authority, identity, "{transport}");
		}
		let weak = super::Address::directory(&format!("ocapn://{key}.clear-keyed-tcp"))
			.unwrap()
			.unwrap();
		assert_eq!(weak.authority, format!("ocapn://{key}.clear-keyed-tcp"));
	}
	#[test]
	fn address_input_preserves_runtime_failures() {
		assert!(super::Address::directory("not an address").unwrap().is_none());
		assert!(super::Address::capability("not a capability").unwrap().is_none());
		let error = glowcap::Error::from(std::io::Error::other("fixture resource failure"));
		let kind = error.kind();
		let message = error.to_string();
		let retained = super::input::<()>(Err(error)).unwrap_err();
		assert_eq!(retained.kind(), kind);
		assert_eq!(retained.to_string(), message);
	}
}
