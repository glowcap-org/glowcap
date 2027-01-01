//! Standalone session options. Everything is parsed before durable custody is
//! acquired, so a refused option never leaves a lock or a half-written state.
use super::{error::Error, transports::Dial};
pub use rooms_platform::serving::Transport;
use std::{collections::BTreeMap, path::PathBuf};

pub struct Config {
	pub memory: rooms_glowcap::MemoryCeiling,
	pub admission: rooms_application::admission::Settings,
	pub state: PathBuf,
	pub transport: Transport,
	pub checkpoint: Option<PathBuf>,
	pub readiness_file: Option<PathBuf>,
	/// The rendezvous relay this peer dials browser members through when a
	/// direct partner advertises a relay route.
	pub relay_url: Option<String>,
	/// The advertised public route for the same relay registry. Dial it through
	/// `relay_url`. Unrelated peer routes are followed normally.
	pub relay_alias_url: Option<String>,
	/// The running Tor endpoint this peer dials onion directories through.
	pub onion_socks: Option<String>,
	/// Deployment transport composition, independent of persisted capabilities.
	pub dial_transports: Vec<Dial>,
	/// The ICE servers a WebRTC dial gathers candidates through.
	pub ice_servers: Vec<glowcap::webrtc::IceServer>,
}

pub const HELP: &str = "rooms-session --state=<directory> [--transport=<transport>]
  --transport=<transport>  tcp, clear-keyed-tcp, noise-tcp, iroh (default), clear-keyed-relay, noise-relay, or onion
  --relay=<ws-url>  the relay a clear-keyed-relay or noise-relay listener registers at (or GLOWCAP_ROOMS_RELAY_URL)
  --relay-public=<ws-url>  that relay as peers dial it, behind a port forward or proxy (or GLOWCAP_ROOMS_RELAY_PUBLIC_URL)
  --local-control  expose this session through <state>/control.sock
  --memory-ceiling=<bytes>  maximum Host memory for this run (default: service share of machine/container)
  --admission-scale=<1..100>  scale default work allowances (default: 1)
  --admission-rates=<class=burst/per-minute,...>  absolute per-class overrides
  --admission-rows=<1..65536>  retained grant row cap (default: 4096)
  --admission-aggregate-scale=<1..100>  root/session pool multiplier (default: 8)
  --checkpoint=<Rooms JSON>  import capability-free managed workspace intent
  --dial-transports=<name>[,<name>...]  install outgoing transports before restoration: noise-tcp, iroh, onion, webrtc, clear-keyed-tcp, tcp (tcp and clear-keyed-tcp are cleartext, and either adds noise-tcp)
  --ice-servers=<url,...>  STUN servers for webrtc dials, or a JSON list of ICE server records (default: a public STUN server)
  --readiness-file=<path>  write the session use link (default: <state>/use.sturdyref)
  Management is published separately in <state>/management.sturdyref
  --reachability=discovery|direct  iroh reachability (default: discovery)
  --bind=<host> --port=<port> --announce-host=<host>  TCP listener options
  --onion-socks=<endpoint> --onion-control=<endpoint>  running Tor endpoints (or GLOWCAP_ONION_SOCKS/CONTROL)
  --port=<port>  onion local forward port; 0 chooses an ephemeral loopback port
  --onion-forward=<absolute-path>  bind a Unix forwarding socket instead (requires --port=0)
  --relay-url=<url>  the rendezvous relay this peer dials browser members through (a listener registers at --relay)
  --relay-alias-url=<url>  redirect this advertised route to --relay-url (same registry)
Options override GLOWCAP_ROOMS_SESSION_* environment variables. TCP defaults to 127.0.0.1:0.
Setting GLOWCAP_ROOMS_PRIVATE_STARTUP withholds bearer links from startup output.
rooms-session --check-ready=<path> [--quiet|--show-link]  validate the readiness file
  Print its sturdyref unless private startup or --quiet selects exit status alone. --show-link explicitly prints it.
";

/// The options beyond the transport's own.
const KEYS: &[&str] = &[
	"memory-ceiling",
	"state",
	"checkpoint",
	"readiness-file",
	"relay-url",
	"relay-alias-url",
	"dial-transports",
	"ice-servers",
];

impl Config {
	/// Every option `parse` reads.
	pub fn options() -> impl Iterator<Item = &'static str> {
		KEYS.iter()
			.chain(Transport::OPTIONS)
			.chain(rooms_application::admission::Settings::OPTIONS)
			.copied()
	}
	/// Whether `parse` reads an option of this name.
	pub fn accepts(key: &str) -> bool {
		Self::options().any(|option| option == key)
	}
	/// The environment variable that stands in for an absent `--<key>`.
	pub fn variable(key: &str) -> String {
		format!("GLOWCAP_ROOMS_SESSION_{}", key.replace('-', "_").to_uppercase())
	}
	/// `None` means help was asked for. Every option may also come from
	/// `GLOWCAP_ROOMS_SESSION_<NAME>`. An argument wins over the environment.
	pub fn parse(
		args: impl IntoIterator<Item = String>,
		env: impl Fn(&str) -> Option<String>,
	) -> Result<Option<Self>, Error> {
		let mut named = BTreeMap::new();
		for arg in args {
			if arg == "--help" || arg == "-h" {
				return Ok(None);
			}
			let (key, value) = arg
				.strip_prefix("--")
				.and_then(|s| s.split_once('='))
				.ok_or_else(|| Error::refused("options use --name=value"))?;
			if !Self::accepts(key) {
				return Err(Error::refused(format!("unknown session option: --{key}")));
			}
			if named.insert(key.to_owned(), value.to_owned()).is_some() {
				return Err(Error::refused(format!("repeated session option: --{key}")));
			}
		}
		let value = |key: &str| {
			named.get(key).cloned().or_else(|| {
				env(&Self::variable(key))
					.map(|s| s.trim().to_owned())
					.filter(|s| !s.is_empty())
			})
		};
		let state = value("state").filter(|s| !s.is_empty()).ok_or_else(|| {
			Error::refused("name durable storage with --state=<directory> or GLOWCAP_ROOMS_SESSION_STATE")
		})?;
		let transport =
			Transport::parse(|key| named.get(key).cloned(), &env, Self::variable, "session").map_err(Error::refused)?;
		let dial_transports = match value("dial-transports") {
			Some(names) => Dial::parse_list(&names, &Dial::ALL).map_err(Error::refused)?,
			None => Vec::new(),
		};
		let ice_servers = super::webrtc::ice_servers(value("ice-servers").as_deref())?;
		Ok(Some(Self {
			memory: rooms_glowcap::MemoryCeiling::parse(value("memory-ceiling").as_deref()).map_err(Error::refused)?,
			admission: rooms_application::admission::Settings::parse_from(
				|key| value(key).map(|v| (v, rooms_application::admission::Source::of(named.contains_key(key)))),
				rooms_application::admission::SESSION_ROWS,
				rooms_application::admission::POOLED_AGGREGATE_SCALE,
			)
			.map_err(String::from)
			.map_err(Error::refused)?,
			state: state.into(),
			transport,
			checkpoint: value("checkpoint").filter(|s| !s.is_empty()).map(Into::into),
			readiness_file: value("readiness-file").filter(|s| !s.is_empty()).map(Into::into),
			relay_url: value("relay-url"),
			relay_alias_url: value("relay-alias-url"),
			onion_socks: env("GLOWCAP_ONION_SOCKS")
				.map(|s| s.trim().to_owned())
				.filter(|s| !s.is_empty()),
			dial_transports,
			ice_servers,
		}))
	}
	pub fn readiness_path(&self) -> PathBuf {
		self.readiness_file
			.clone()
			.unwrap_or_else(|| self.state.join("use.sturdyref"))
	}
}
