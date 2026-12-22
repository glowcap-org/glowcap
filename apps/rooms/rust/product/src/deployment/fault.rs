//! Why deployment work stopped, and who may read it. A sentence written in
//! this module names no secret, so an operator's page can show it. An error
//! from anywhere else can quote a capability link or a host path, so only the
//! controller's own output carries it.
use std::fmt;

pub(crate) enum Fault {
	/// A sentence written in this module.
	Said(String),
	/// An error another library or the system returned.
	Foreign(Box<dyn std::error::Error>),
}
impl Fault {
	/// The sentence an operator's page may show.
	pub fn shown(&self) -> Option<&str> {
		match self {
			Self::Said(sentence) => Some(sentence),
			Self::Foreign(_) => None,
		}
	}
	/// The same fault, naming the step that met it.
	pub fn during(self, step: &str) -> Self {
		match self {
			Self::Said(sentence) => Self::Said(format!("{step}: {sentence}")),
			Self::Foreign(error) => Self::Foreign(format!("{step}: {error}").into()),
		}
	}
}
/// Everything known, for the host.
impl fmt::Display for Fault {
	fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
		match self {
			Self::Said(sentence) => f.write_str(sentence),
			Self::Foreign(error) => error.fmt(f),
		}
	}
}
impl fmt::Debug for Fault {
	fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
		fmt::Display::fmt(self, f)
	}
}
impl From<&'static str> for Fault {
	fn from(sentence: &'static str) -> Self {
		Self::Said(sentence.to_owned())
	}
}
// Formatted context can contain paths, subprocess output or capabilities.
// Only opt in to showing it when every field belongs in the operator view.
impl From<String> for Fault {
	fn from(detail: String) -> Self {
		Self::Foreign(detail.into())
	}
}
/// Each foreign error is named here, so a new one is a choice made in review.
macro_rules! foreign {
	($($error:ty),+ $(,)?) => {$(
		impl From<$error> for Fault {
			fn from(error: $error) -> Self {
				Self::Foreign(Box::new(error))
			}
		}
	)+};
}
foreign!(
	std::io::Error,
	std::str::Utf8Error,
	std::string::FromUtf8Error,
	std::num::TryFromIntError,
	std::time::SystemTimeError,
	std::fs::TryLockError,
	serde_json::Error,
	tokio::time::error::Elapsed,
	nix::errno::Errno,
	nix::poll::PollTimeoutTryFromError,
	glowcap::Error,
	Box<glowcap::Error>,
	rooms_glowcap::client::Error,
	rooms_platform::storage::StorageError,
);
