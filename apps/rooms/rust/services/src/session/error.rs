//! One failure vocabulary for the session peer. Every tier below renders into
//! it once, and the CapTP boundary renders it into a break reason once.
use rooms_application::failure::Retry;
use rooms_platform::storage::StorageError;
use std::{borrow::Cow, fmt};

impl From<rooms_platform::serving::OpenError> for Error {
	fn from(error: rooms_platform::serving::OpenError) -> Self {
		Self::Listener(Box::new(error))
	}
}

/// Why a session-peer operation did not complete.
///
/// The arms from `Refused` to `Uncertain` are the classes a caller acts on, in
/// the same vocabulary the runtime uses, so a failure that crosses into this
/// process keeps the answer to "can asking again work?". Each carries its
/// diagnosis as text because that text is also a contract: over CapTP it is
/// the exact break reason an attached view shows, and for options it is the
/// exact line the operator reads. Foreign causes are boxed so a `Result` of
/// this type stays small on every hot return path.
#[derive(Debug)]
pub enum Error {
	Admission {
		refusal: rooms_application::admission::Refusal,
		owner: Option<rooms_application::admission::Owner>,
	},
	Context {
		operation: Cow<'static, str>,
		source: Box<Self>,
	},
	/// A failure that names its own catalog code, which owns its retry class.
	Coded {
		code: rooms_application::failure::FailureCode,
		detail: Cow<'static, str>,
	},
	Refused(Cow<'static, str>),
	/// Caller-supplied arguments, or a retained document, failed validation.
	Invalid(Cow<'static, str>),
	/// Work already admitted by an owner must finish before it can take more.
	Busy(Cow<'static, str>),
	/// Retained capacity, a budget, or a namespace is exhausted.
	Exhausted(Cow<'static, str>),
	/// The intent, generation, or context the request named has been superseded.
	Stale(Cow<'static, str>),
	Closed(Cow<'static, str>),
	/// An effect was sent but its answer was lost, so whether it applied is
	/// unknown. Only a withdrawal or a fresh observation is safe.
	Uncertain(Cow<'static, str>),
	Storage(Box<dyn std::error::Error + Send + Sync>),
	Platform(Box<dyn std::error::Error + Send + Sync>),
	Captp(Box<glowcap::Error>),
	/// A remote application failure. The single-threaded runtime cannot move
	/// its shared source here, but its exact retry verdict still crosses.
	Peer {
		reason: String,
		retry: Retry,
	},
	Listener(Box<rooms_platform::serving::OpenError>),
	Io {
		what: &'static str,
		source: std::io::Error,
	},
	/// A cleanup that failed while the peer was already failing. The primary
	/// cause stays first. The cleanup keeps its own name instead of being
	/// folded into a sentence.
	Cleanup {
		primary: Box<Error>,
		cleanup: Box<Error>,
	},
}

#[derive(Debug)]
struct TextError(String);
impl fmt::Display for TextError {
	fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
		f.write_str(&self.0)
	}
}
impl std::error::Error for TextError {}

impl Error {
	pub fn refused(text: impl Into<Cow<'static, str>>) -> Self {
		Self::Refused(text.into())
	}
	pub fn invalid(text: impl Into<Cow<'static, str>>) -> Self {
		Self::Invalid(text.into())
	}
	pub fn busy(text: impl Into<Cow<'static, str>>) -> Self {
		Self::Busy(text.into())
	}
	pub fn exhausted(text: impl Into<Cow<'static, str>>) -> Self {
		Self::Exhausted(text.into())
	}
	pub fn stale(text: impl Into<Cow<'static, str>>) -> Self {
		Self::Stale(text.into())
	}
	pub fn closed(text: impl Into<Cow<'static, str>>) -> Self {
		Self::Closed(text.into())
	}
	/// An effect whose answer nobody observed. The caller must read the state
	/// back rather than send it again.
	pub fn uncertain(text: impl Into<Cow<'static, str>>) -> Self {
		Self::Uncertain(text.into())
	}
	pub fn io(what: &'static str) -> impl FnOnce(std::io::Error) -> Self {
		move |source| Self::Io { what, source }
	}
	/// The catalog code this failure names: its own, its primary cause's, or
	/// the one the binding's refusal line leads with.
	pub fn code(&self) -> Option<rooms_application::failure::FailureCode> {
		match self {
			Self::Admission { refusal, .. } => Some(refusal.code()),
			Self::Coded { code, .. } => Some(*code),
			Self::Context { source, .. } => source.code(),
			Self::Cleanup { primary, .. } => primary.code(),
			Self::Captp(error) => rooms_glowcap::client::binding_failure(error).map(|failure| failure.code),
			Self::Refused(_)
			| Self::Invalid(_)
			| Self::Busy(_)
			| Self::Exhausted(_)
			| Self::Stale(_)
			| Self::Closed(_)
			| Self::Uncertain(_)
			| Self::Storage(_)
			| Self::Platform(_)
			| Self::Peer { .. }
			| Self::Listener(_)
			| Self::Io { .. } => None,
		}
	}
	/// Keep `self` as the primary cause and retain a failed cleanup beside it.
	pub fn retain(self, cleanup: Self) -> Self {
		Self::Cleanup {
			primary: Box::new(self),
			cleanup: Box::new(cleanup),
		}
	}
}
impl crate::cleanup::Failure for Error {
	fn with_cleanup(self, cleanup: Self) -> Self {
		self.retain(cleanup)
	}
}

impl fmt::Display for Error {
	fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
		match self {
			Self::Admission { refusal, owner } => f.write_str(&refusal.line(*owner)),
			Self::Context { operation, source } => write!(f, "{operation}: {source}"),
			Self::Coded { code, detail } => f.write_str(&code.line(detail)),
			Self::Refused(text)
			| Self::Invalid(text)
			| Self::Busy(text)
			| Self::Exhausted(text)
			| Self::Stale(text)
			| Self::Closed(text)
			| Self::Uncertain(text) => f.write_str(text),
			Self::Storage(e) | Self::Platform(e) => e.fmt(f),
			Self::Captp(e) => e.fmt(f),
			Self::Peer { reason, .. } => f.write_str(reason),
			Self::Listener(e) => e.fmt(f),
			Self::Io { what, source } => write!(f, "{what}: {source}"),
			Self::Cleanup { primary, cleanup } => write!(f, "{primary}; cleanup also failed: {cleanup}"),
		}
	}
}

impl std::error::Error for Error {
	fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
		match self {
			Self::Admission { .. } | Self::Coded { .. } => None,
			Self::Context { source, .. } => Some(source.as_ref()),
			Self::Storage(e) | Self::Platform(e) => Some(e.as_ref()),
			Self::Captp(e) => Some(e.as_ref()),
			Self::Listener(e) => Some(e.as_ref()),
			Self::Io { source, .. } => Some(source),
			Self::Cleanup { primary, .. } => Some(primary.as_ref()),
			Self::Refused(_)
			| Self::Invalid(_)
			| Self::Busy(_)
			| Self::Exhausted(_)
			| Self::Stale(_)
			| Self::Closed(_)
			| Self::Uncertain(_)
			| Self::Peer { .. } => None,
		}
	}
}

impl From<StorageError> for Error {
	fn from(e: StorageError) -> Self {
		Self::Storage(Box::new(e))
	}
}
impl From<glowcap::Error> for Error {
	fn from(e: glowcap::Error) -> Self {
		Self::Captp(Box::new(e))
	}
}
impl From<Box<glowcap::Error>> for Error {
	fn from(e: Box<glowcap::Error>) -> Self {
		Self::Captp(e)
	}
}

/// Lift a runtime failure into the peer's vocabulary, class for class.
///
/// The two types cannot be one. The runtime keeps its typed sources behind
/// `Rc` so a single completion can be handed to every observer of a
/// single-threaded session, while a peer process moves failures across
/// threads. What does carry across is the class, and this is the one place it
/// is preserved rather than flattened.
impl From<rooms_runtime::Error> for Error {
	fn from(error: rooms_runtime::Error) -> Self {
		use rooms_runtime::Error as Shared;
		match error {
			Shared::Admission { refusal, owner } => Self::Admission { refusal, owner },
			Shared::Context { operation, source } => Self::Context {
				operation,
				source: Box::new(Self::from(*source)),
			},
			Shared::Coded { code, detail, .. } => Self::Coded { code, detail },
			Shared::Refused(e) => Self::Refused(e),
			Shared::Invalid(e) => Self::Invalid(e),
			Shared::Busy(e) => Self::Busy(e),
			Shared::Exhausted(e) => Self::Exhausted(e),
			Shared::Stale(e) => Self::Stale(e),
			Shared::Closed(e) => Self::Closed(e),
			Shared::Uncertain(e) => Self::Uncertain(e),
			// The binding's diagnosis is refcounted for the runtime's observers
			// and not shareable across threads, so this tier takes its own copy.
			Shared::Captp(e) => Self::Captp(Box::new(e.as_ref().clone())),
			// The source is not shared across this thread boundary. Its reason
			// and retry verdict are, so a coded peer refusal does not become the
			// local policy class merely because it crossed processes.
			Shared::Peer(e) => Self::Peer {
				retry: e.retry(),
				reason: e.to_string(),
			},
			Shared::Storage(e) => Self::Storage(Box::new(TextError(e.to_string()))),
			Shared::Platform(e) => Self::Platform(Box::new(TextError(e.to_string()))),
			Shared::Cleanup { primary, cleanup } => Self::from(*primary).retain(Self::from(*cleanup)),
		}
	}
}

#[cfg(test)]
mod tests {
	use super::Error;
	use rooms_application::failure::{FailureCode, Retry};
	use rooms_runtime::Error as Shared;

	/// Every class the runtime can report has to arrive here as the same
	/// class. A hop that flattens one costs the caller the only fact it acts
	/// on, and nothing else in this crate would notice.
	#[test]
	fn every_runtime_class_survives_the_hop_into_the_peer() {
		assert!(matches!(Error::from(Shared::refused("no")), Error::Refused(_)));
		assert!(matches!(Error::from(Shared::invalid("shape")), Error::Invalid(_)));
		assert!(matches!(Error::from(Shared::busy("working")), Error::Busy(_)));
		assert!(matches!(Error::from(Shared::exhausted("full")), Error::Exhausted(_)));
		assert!(matches!(Error::from(Shared::stale("moved")), Error::Stale(_)));
		assert!(matches!(Error::from(Shared::closed("gone")), Error::Closed(_)));
		assert!(matches!(Error::from(Shared::uncertain("lost")), Error::Uncertain(_)));
		assert!(matches!(
			Error::from(Shared::storage_message("disk")),
			Error::Storage(_)
		));
		// A coded failure keeps its code, which owns its retry class.
		let coded = Error::from(Shared::coded(FailureCode::LinkPreviewTimedOut, "the site was slow"));
		assert!(matches!(
			&coded,
			Error::Coded {
				code: FailureCode::LinkPreviewTimedOut,
				..
			}
		));
		assert_eq!(coded.to_string(), "link-preview-timed-out: the site was slow");
	}

	/// A primary failure keeps its place, and the cleanup retained behind it
	/// keeps its own class rather than becoming part of a sentence.
	#[test]
	fn a_retained_cleanup_crosses_with_both_classes_intact() {
		let folded = Shared::invalid("bad request").retain(Shared::storage_message("flush failed"));
		let Error::Cleanup { primary, cleanup } = Error::from(folded) else {
			panic!("the peer must keep both failures")
		};
		assert!(matches!(*primary, Error::Invalid(_)));
		assert!(matches!(*cleanup, Error::Storage(_)));
	}

	#[test]
	fn a_peer_retry_verdict_survives_the_thread_boundary() {
		let peer = Shared::peer(rooms_glowcap::client::Error::Timeout("late"));
		assert!(matches!(
			Error::from(peer),
			Error::Peer {
				retry: Retry::AfterStateChange,
				..
			}
		));
	}

	/// A binding failure is read by the line its refusal leads with, and the
	/// typed arms by their code, through any context or cleanup around them.
	#[tokio::test]
	async fn the_code_is_read_from_every_arm_that_carries_one() {
		rooms_testing::local_set::run(async {
			let unreadable = FailureCode::SessionStateUnreadable;
			let coded = Error::from(Shared::coded(unreadable, "other form"));
			assert_eq!(coded.code(), Some(unreadable));
			assert_eq!(
				Error::from(Shared::admission(rooms_application::admission::Refusal::Capacity, None)).code(),
				Some(FailureCode::AdmissionBusy)
			);
			let wrapped = Error::from(Shared::coded(unreadable, "other form").with_context("opening"))
				.retain(Error::closed("cleanup"));
			assert_eq!(wrapped.code(), Some(unreadable));
			assert_eq!(Error::refused(unreadable.line("other form")).code(), None);

			let server = glowcap::Host::from_seed([31; 32]).unwrap();
			let caller = glowcap::Host::from_seed([32; 32]).unwrap();
			let (left, right) = tokio::io::duplex(4096);
			let locator = glowcap::Locator::bare("tcp", "127.0.0.1:9000");
			let budget = Some(std::time::Duration::from_secs(2));
			let (dialed, accepted) = tokio::join!(
				glowcap::Session::dial_over(&caller, &locator, left, budget),
				glowcap::Session::accept_over(&server, "tcp", "127.0.0.1:9000", "127.0.0.1:9000", right, budget)
			);
			let (dialed, accepted) = (dialed.unwrap(), accepted.unwrap());
			let _refusing = accepted
				.publish("refusing", move |_, _| Err(unreadable.line("other form")))
				.unwrap();
			let target = dialed.fetch("refusing").await.unwrap();
			let refused = dialed.send(&target, "open", &[]).await.unwrap_err();
			assert_eq!(Error::from(refused).code(), Some(unreadable));
			drop((target, _refusing, dialed, accepted));
			for host in [caller, server] {
				host.close(glowcap::PendingWork::Cancel).await.unwrap();
			}
		})
		.await;
	}
}
