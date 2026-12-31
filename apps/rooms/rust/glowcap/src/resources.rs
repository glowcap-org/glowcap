//! Rooms service memory ceilings.
use glowcap::Host;
use std::num::NonZeroU64;

/// A Rooms program that owns a Host. Each service runs alone in its process,
/// so each takes its own share of the machine or container. A browser tab
/// takes a share of the memory its WebAssembly module can grow to.
#[derive(Clone, Copy, Debug)]
pub enum Service {
	Server,
	Session,
	Archive,
	Irc,
	Browser,
}

impl Service {
	/// Each process computes its own share. Two services in the same
	/// container see the same total, including any other copies of themselves.
	const fn memory_percent(self) -> u32 {
		match self {
			Self::Server => 25,
			Self::Session => 15,
			Self::Archive => 10,
			Self::Irc => 10,
			Self::Browser => 25,
		}
	}
}

/// An explicit startup ceiling, or the service's default machine share.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct MemoryCeiling(Option<NonZeroU64>);
impl MemoryCeiling {
	/// Parse the decimal byte count before acquiring a service's resources.
	pub fn parse(value: Option<&str>) -> Result<Self, String> {
		value
			.map(|text| {
				if text.is_empty() || !text.bytes().all(|byte| byte.is_ascii_digit()) {
					return Err("--memory-ceiling must be a positive decimal byte count".into());
				}
				text.parse::<NonZeroU64>()
					.map_err(|_| "--memory-ceiling must be a positive decimal byte count that fits u64".into())
			})
			.transpose()
			.map(Self)
	}
	/// Apply the ceiling once at startup. A missing machine measurement keeps
	/// the existing unlimited default. An explicit ceiling always applies.
	pub fn start(self, host: &Host, service: Service) -> glowcap::Result<()> {
		let ceiling = match self.0 {
			Some(bytes) => Some(bytes),
			None => glowcap::machine_memory_share(service.memory_percent())?.and_then(NonZeroU64::new),
		};
		if let Some(bytes) = ceiling {
			host.set_memory_limit(Some(bytes))?;
		}
		Ok(())
	}
}

#[cfg(all(test, not(target_arch = "wasm32")))]
mod tests {
	use super::*;
	use glowcap::PendingWork;

	#[test]
	fn a_ceiling_is_an_explicit_positive_byte_count() {
		assert_eq!(MemoryCeiling::parse(None).unwrap(), MemoryCeiling::default());
		assert_eq!(MemoryCeiling::parse(Some("1048576")).unwrap().0.unwrap().get(), 1048576);
		for invalid in ["", "0", "-1", "+1", " 1", "1.5", "18446744073709551616"] {
			assert!(MemoryCeiling::parse(Some(invalid)).is_err(), "{invalid}");
		}
	}

	#[tokio::test(flavor = "current_thread")]
	async fn an_explicit_ceiling_overrides_the_machine_share() {
		tokio::task::LocalSet::new()
			.run_until(async {
				let host = Host::from_seed([31; 32]).unwrap();
				let limit = host.least_memory_limit().unwrap() * 4;
				let configured = MemoryCeiling::parse(Some(&limit.to_string())).unwrap();
				configured.start(&host, Service::Session).unwrap();
				assert_eq!(host.memory_limit().unwrap(), NonZeroU64::new(limit));
				host.close(PendingWork::Cancel).await.unwrap();
			})
			.await;
	}

	#[tokio::test(flavor = "current_thread")]
	async fn a_refused_startup_ceiling_preserves_the_hosts_prior_limit() {
		tokio::task::LocalSet::new()
			.run_until(async {
				let host = Host::from_seed([32; 32]).unwrap();
				let before = host.memory_limit().unwrap();
				let too_small = MemoryCeiling::parse(Some("1")).unwrap();
				assert!(too_small.start(&host, Service::Server).is_err());
				assert_eq!(host.memory_limit().unwrap(), before);
				host.close(PendingWork::Cancel).await.unwrap();
			})
			.await;
	}
}
