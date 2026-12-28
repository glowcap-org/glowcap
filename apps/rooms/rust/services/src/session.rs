//! Process composition for one managed Rooms workspace. Loam owns
//! authority, the runtime owns callbacks and effects, and adapters own I/O.
pub mod attached;
mod config;
pub mod control;
mod error;
mod local;
mod notice;
mod peer;
mod readiness;
mod transports;
mod webrtc;

pub use config::{Config, HELP, Transport};
pub use error::Error;
pub use local::{Event, Local};
pub use notice::{Notice, Report};
pub use peer::{Peer, released};
pub use rooms_runtime::session::managed::ReleaseState;
pub use transports::Dial;

use std::future::Future;

/// Run one peer inside a current-thread `LocalSet` until `shutdown` resolves.
/// `ready` receives the workspace use sturdyref after storage and publication
/// are admitted, followed by its independent management sturdyref. `report`
/// receives every failure that has no caller left to answer. A `shutdown`
/// that resolves while the peer opens ends the run before `ready`.
pub async fn run(
	config: Config,
	shutdown: impl Future<Output = ()>,
	ready: impl FnOnce(&str, &str),
	report: Report,
) -> Result<(), Error> {
	let mut shutdown = std::pin::pin!(shutdown);
	let Some(peer) = Peer::open_until(config, report, &mut shutdown).await? else {
		return Ok(());
	};
	ready(peer.link(), peer.management_link());
	peer.run(shutdown).await
}

#[cfg(test)]
mod tests;
