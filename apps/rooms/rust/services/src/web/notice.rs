//! Operator-facing events emitted by the web front.
use std::{fmt, rc::Rc};

#[derive(Debug)]
pub enum Notice {
	SharedSession(crate::session::Notice),
	CompilingAssets,
	AssetRefreshFailed(String),
	AssetUnavailable(String),
	IceUnavailable(String),
	HttpAcceptRefused(String),
	HttpConnectionEnded(String),
	RelayEnded {
		cause: String,
		times: u32,
	},
	/// A page origin the relay turned away. `admitting` is the option value
	/// that lets it in beside what is listed, when the value is exactly an
	/// origin the option takes.
	OriginRefused {
		origin: String,
		admitting: Option<String>,
		times: u32,
	},
	/// The relay turned a browser away because `what` had none free.
	RelayFull {
		what: &'static str,
		variable: &'static str,
		times: u32,
	},
	ShutdownConnectionEnded(String),
	AttachedDirectory(String),
	DirectoryExited(String),
	/// The restarted directory's `ROOMS-*` lines, when they changed.
	DirectoryRelinked(Vec<String>),
	AttachedDirectoryEnded,
	DirectoryRestartFailed {
		cause: String,
		delay_ms: u128,
	},
	ChildOutputEnded {
		label: &'static str,
		cause: String,
	},
	ChildOutputTaskFailed {
		label: &'static str,
		cause: String,
	},
	ChildShutdownRequestFailed(String),
	AnnouncementUnread(String),
}

impl fmt::Display for Notice {
	fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
		match self {
			Self::SharedSession(notice) => write!(f, "shared session: {notice}"),
			Self::CompilingAssets => f.write_str("compiling browser assets"),
			Self::AssetRefreshFailed(cause) => write!(f, "refreshing assets failed: {cause}"),
			Self::AssetUnavailable(cause) => write!(f, "asset unavailable: {cause}"),
			Self::IceUnavailable(cause) => write!(f, "{cause}"),
			Self::HttpAcceptRefused(cause) => write!(f, "HTTP accept refused, retrying: {cause}"),
			Self::HttpConnectionEnded(cause) => write!(f, "HTTP connection ended: {cause}"),
			Self::RelayEnded { cause, times: 1 } => write!(f, "relay ended: {cause}"),
			Self::RelayEnded { cause, times } => write!(f, "relay ended: {cause} ({times} times in a row)"),
			Self::OriginRefused {
				origin,
				admitting,
				times,
			} => {
				match admitting {
					Some(list) => write!(
						f,
						"refused a Rooms page from {origin}. To let it in, start with --allow-origin={list}"
					)?,
					None => write!(
						f,
						"refused a Rooms page from {origin:?}, which is not an origin the option takes"
					)?,
				}
				if *times > 1 {
					write!(f, " ({times} times in a row)")?;
				}
				Ok(())
			}
			Self::RelayFull { what, variable, times } => {
				write!(
					f,
					"turned a browser away: the relay is at its limit of {what}. Raise {variable} to let more in"
				)?;
				if *times > 1 {
					write!(f, " ({times} times in a row)")?;
				}
				Ok(())
			}
			Self::ShutdownConnectionEnded(cause) => write!(f, "connection ended during shutdown: {cause}"),
			Self::AttachedDirectory(locator) => write!(f, "attaching to the existing directory at {locator}"),
			Self::DirectoryExited(status) => write!(f, "Rooms server exited ({status}); restarting"),
			Self::DirectoryRelinked(lines) => {
				write!(
					f,
					"the restarted directory minted new links\n\nrooms: {}\n",
					crate::server::readiness::KEEP_LINKS_PRIVATE
				)?;
				for line in lines {
					write!(f, "\n{line}")?;
				}
				Ok(())
			}
			Self::AttachedDirectoryEnded => f.write_str("attached directory is gone; taking ownership"),
			Self::DirectoryRestartFailed { cause, delay_ms } => {
				write!(f, "directory restart failed: {cause}; retrying in {delay_ms} ms")
			}
			Self::ChildOutputEnded { label, cause } => write!(f, "reading {label} output ended early: {cause}"),
			Self::ChildOutputTaskFailed { label, cause } => write!(f, "the {label} output reader failed: {cause}"),
			Self::ChildShutdownRequestFailed(cause) => write!(f, "requesting child shutdown failed: {cause}"),
			Self::AnnouncementUnread(cause) => {
				write!(f, "nobody read the readiness announcement on stdout: {cause}")
			}
		}
	}
}

pub type Report = Rc<dyn Fn(Notice)>;

/// Collapses a failure that repeats with the same cause, such as a browser
/// retrying a peer that is gone. The first occurrence is reported, then the
/// count each time it doubles, so a persistent failure stays visible in a
/// logarithmic number of lines.
#[derive(Default)]
pub(super) struct Repeats {
	last: Option<String>,
	times: u32,
}
impl Repeats {
	/// The number of times `cause` has now repeated, when that count is worth
	/// reporting.
	pub(super) fn observe(&mut self, cause: &str) -> Option<u32> {
		if self.last.as_deref() == Some(cause) {
			self.times = self.times.saturating_add(1);
		} else {
			self.last = Some(cause.to_owned());
			self.times = 1;
		}
		self.times.is_power_of_two().then_some(self.times)
	}
}

#[cfg(test)]
mod tests {
	use super::Repeats;

	#[test]
	fn a_repeated_cause_is_reported_when_its_count_doubles() {
		let mut repeats = Repeats::default();
		let reported: Vec<_> = (0..9).map(|_| repeats.observe("peer.iroh: timed out")).collect();
		assert_eq!(
			reported,
			[Some(1), Some(2), None, Some(4), None, None, None, Some(8), None]
		);
		assert_eq!(repeats.observe("other.iroh: timed out"), Some(1));
	}
}
