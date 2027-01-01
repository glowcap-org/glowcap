//! Reaching a session over CapTP: a Host, a Runtime with the transport the
//! link names, and an attached view. `serve` dials with a Host built from its
//! stored identity so its peers see one bot. An action verb dials with a fresh
//! Host and leaves nothing behind.
use crate::{
	error::Error,
	link::Link,
	rooms::{Called, DirectCall, DirectWork, Handle},
};
use glowcap::{Host, PendingWork, Runtime, RuntimeConfig, iroh};
use rooms_glowcap::client::workspace::Hosting;
use rooms_platform::HostPlatform;
use rooms_services::session::attached::{self, View};
use std::fmt;

/// The transports a session link can name that this bot dials.
#[derive(Clone, Copy)]
enum Family {
	Tcp(&'static str),
	Iroh,
}

/// Where a bot dials and as whom.
pub struct Dial {
	link: Link,
	/// Where the session is, parsed once so a hosted link is made from it.
	locator: glowcap::Locator,
	family: Family,
	seed: Option<[u8; 32]>,
	/// How many connections this dial has made, which numbers the next.
	made: std::cell::Cell<u64>,
}

/// Why a dial did not produce a view.
#[derive(Debug)]
pub enum Failure {
	/// The Host or its Runtime could not be opened.
	Platform(glowcap::Error),
	/// The session refused or did not answer the attach.
	Attach(attached::Error),
}

impl fmt::Display for Failure {
	fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
		match self {
			Self::Platform(error) => write!(f, "the bot's CapTP host could not start: {error}"),
			Self::Attach(error) => error.fmt(f),
		}
	}
}

/// A dialed session. Closing it releases the Host and every connection.
pub struct Live {
	/// The first assigned home nickname observed on this connection.
	pub(super) nickname: std::cell::OnceCell<String>,
	pub(super) read_home: std::cell::Cell<bool>,
	pub(super) presence: super::presence::Readers,
	runtime: Runtime,
	pub view: View<HostPlatform>,
	pub grant: String,
	pub locator: glowcap::Locator,
	/// Which of the dial's connections this is, so a hosted object is named
	/// with the connection whose hosting holds it.
	pub number: u64,
	/// The hosting this connection holds, made when the first object opens.
	/// The session allows one per access and ends it with the connection.
	hosting: tokio::sync::OnceCell<Hosting<HostPlatform>>,
}

impl Live {
	/// Reuse a workspace read for the operator card without exposing a local path.
	pub(super) fn observe_home(&self, snapshot: Option<&attached::Snapshot>) {
		if self.nickname.get().is_none()
			&& let Some(snapshot) = snapshot
			&& let Some(home) = snapshot.intent.directories.as_slice().iter().find(|row| row.home)
			&& let Some(nick) = home.assigned_nick.as_ref().and_then(|name| name.text().as_str())
		{
			self.nickname.get_or_init(|| nick.to_owned());
		}
	}

	/// The hosting of this connection, attached on first use. Each call of a
	/// control the session sends its inbox joins `calls`, named with this
	/// connection.
	pub async fn hosting(
		&self,
		calls: &tokio::sync::mpsc::Sender<Called>,
		direct_calls: &tokio::sync::mpsc::Sender<DirectWork>,
	) -> Result<&Hosting<HostPlatform>, attached::Error> {
		self.hosting
			.get_or_try_init(|| async {
				let (calls, connection) = (calls.clone(), self.number);
				let host = self.runtime.host().clone();
				let attached = self.view.session().borrowed();
				let direct_calls = direct_calls.clone();
				let inbox = self
					.runtime
					.host()
					.spawn(move |verb, args| {
						use rooms_glowcap::client::direct::continuation::{PROCESS_REQUEST, ProcessRequest};
						if verb == Some(PROCESS_REQUEST) {
							let sender = glowcap::current_session().map_err(|error| error.to_string())?;
							if !sender.is_some_and(|sender| sender.same_session(&attached)) {
								return Err("direct continuation requires its attached workspace".into());
							}
							let slot = direct_calls
								.try_reserve()
								.map_err(|_| "direct continuation inbox is busy")?;
							let request = ProcessRequest::decode(args).ok_or("invalid direct continuation request")?;
							let reply = host.defer_turn().map_err(|error| error.to_string())?;
							let handle = Handle {
								connection,
								object: request.object,
							};
							slot.send(DirectWork::Call(DirectCall { handle, request, reply }));
							return Ok(glowcap::Argument::Void);
						}
						if verb != Some(rooms_glowcap::live::CALL) {
							return Err("unknown live hosting request".into());
						}
						let call = rooms_glowcap::live::read_call(args)?;
						let handle = Handle {
							connection,
							object: call.object,
						};
						// tolerant: a call that finds the queue full goes unanswered.
						// The session refuses it to its caller once it has waited
						// MAX_CALL_MS unsettled.
						let _ = calls.try_send(Called { handle, call });
						Ok(glowcap::Argument::Void)
					})
					.map_err(|error| attached::Error::Unreachable(error.into()))?;
				self.view.live_hosting(&inbox).await
			})
			.await
	}

	/// Close the Host. A failure here has no caller who can act on it, so it
	/// is reported to the caller to note and the Host is gone either way.
	pub async fn close(&self) -> Result<(), glowcap::Error> {
		self.runtime.close(PendingWork::Cancel).await
	}
}

/// Refuse a cleartext `tcp` link that leaves this machine. Plain `tcp`
/// carries the bot's traffic unencrypted and unauthenticated, so it is for a
/// session on the same machine. `designator` is the link's `host:port`.
fn cleartext_reach(designator: &str) -> Result<(), Error> {
	let host = designator.rsplit_once(':').map_or(designator, |(host, _)| host);
	if rooms_application::host::loopback(host) {
		return Ok(());
	}
	Err(Error::Config(
		"this session link uses plain tcp to another machine, which nobody could trust. Issue the access from a session that serves clear-keyed-tcp or noise-tcp, or reach the session on this machine"
			.into(),
	))
}

impl Dial {
	/// Dial `link`. With a `seed` the Host keeps that identity across dials.
	/// A link on a transport this bot does not dial is a configuration error.
	pub fn new(link: Link, seed: Option<[u8; 32]>) -> Result<Self, Error> {
		let parsed = glowcap::parse_sturdyref(link.as_str(), glowcap::CaptpVersion::V1_0)
			.map_err(|_| Error::Config("the session link cannot be read".into()))?;
		let family = match parsed.locator.transport.as_str() {
			glowcap::TRANSPORT_TCP => {
				cleartext_reach(&parsed.locator.designator)?;
				Family::Tcp(glowcap::TRANSPORT_TCP)
			}
			glowcap::TRANSPORT_CLEAR_KEYED_TCP => Family::Tcp(glowcap::TRANSPORT_CLEAR_KEYED_TCP),
			glowcap::TRANSPORT_NOISE_TCP => Family::Tcp(glowcap::TRANSPORT_NOISE_TCP),
			glowcap::TRANSPORT_IROH => Family::Iroh,
			other => {
				return Err(Error::Config(format!(
					"the bot attaches over tcp, clear-keyed-tcp, noise-tcp, or iroh, and this link names {other}"
				)));
			}
		};
		Ok(Self {
			link,
			locator: parsed.locator,
			family,
			seed,
			made: std::cell::Cell::new(0),
		})
	}

	/// Open a Host and Runtime and attach a view. A failed attach closes what
	/// it opened.
	pub async fn attach(&self) -> Result<Live, Failure> {
		let options = rooms_glowcap::host_options();
		let host = match self.seed {
			Some(seed) => Host::from_seed_with_options(seed, options),
			None => Host::with_options(options),
		}
		.map_err(Failure::Platform)?;
		let provider = match self.family {
			Family::Tcp(transport) => glowcap::tcp::provider(rooms_platform::serving::tcp_config([transport])),
			Family::Iroh => iroh::provider(rooms_platform::serving::iroh_config(iroh::Reachability::Discovery)),
		};
		let runtime = match Runtime::open(RuntimeConfig::providers([provider]).adopt_host(&host)).await {
			Ok(runtime) => runtime,
			Err(error) => {
				// best-effort: the failure to open is the report, and an unopened
				// Host holds nothing a later dial would miss.
				let _ = host.close(PendingWork::Cancel).await;
				return Err(Failure::Platform(error));
			}
		};
		match View::attach(&runtime, HostPlatform, self.link.as_str()).await {
			Ok(view) => Ok(Live {
				nickname: Default::default(),
				read_home: Default::default(),
				presence: Default::default(),
				runtime,
				view,
				grant: self.link.fingerprint(),
				locator: self.locator.clone(),
				number: self.made.replace(self.made.get().saturating_add(1)),
				hosting: tokio::sync::OnceCell::new(),
			}),
			Err(error) => {
				// best-effort: the attach error is the report, and the Host is
				// discarded whether or not it closes cleanly.
				let _ = runtime.close(PendingWork::Cancel).await;
				Err(Failure::Attach(error))
			}
		}
	}
}

#[cfg(test)]
mod tests {
	use super::{Dial, cleartext_reach};
	use crate::link::Link;

	/// The designator a link names, read the way `Dial::new` reads it.
	fn designator(link: &str) -> String {
		glowcap::parse_sturdyref(link, glowcap::CaptpVersion::V1_0)
			.unwrap()
			.locator
			.designator
	}

	#[test]
	fn plain_tcp_reaches_only_this_machine() {
		for link in [
			"ocapn://127.0.0.1%3A9201.tcp/s/Ym9hcmQ",
			"ocapn://127.0.0.2%3A9201.tcp/s/Ym9hcmQ",
			"ocapn://localhost%3A9201.tcp/s/Ym9hcmQ",
			"ocapn://%5B%3A%3A1%5D%3A9201.tcp/s/Ym9hcmQ",
		] {
			assert!(cleartext_reach(&designator(link)).is_ok(), "{link}");
		}
		for link in [
			"ocapn://192.168.1.4%3A9201.tcp/s/Ym9hcmQ",
			"ocapn://rooms.example%3A9201.tcp/s/Ym9hcmQ",
			"ocapn://%5B2001%3Adb8%3A%3A1%5D%3A9201.tcp/s/Ym9hcmQ",
		] {
			assert!(cleartext_reach(&designator(link)).is_err(), "{link}");
		}
	}

	#[test]
	fn a_dial_refuses_plain_tcp_to_another_machine_before_it_connects() {
		let dial = |link: &str| Dial::new(Link::parse(link).unwrap(), None);
		assert!(dial("ocapn://127.0.0.1%3A9201.tcp/s/Ym9hcmQ").is_ok());
		let Err(refused) = dial("ocapn://192.168.1.4%3A9201.tcp/s/Ym9hcmQ") else {
			panic!("a plain tcp link to another machine was dialed");
		};
		assert!(refused.to_string().contains("plain tcp"), "{refused}");
		assert!(dial("ocapn://192.168.1.4%3A9201.noise-tcp/s/Ym9hcmQ").is_ok());
	}
}
