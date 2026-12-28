//! What the peer tells its operator about failures that have no caller left to
//! answer. The library records them. The binary decides where they go.
use rooms_platform::{serving::PartnerNotice, storage::session::Recovery};
use rooms_runtime::session::managed::MembershipTarget;
use std::{collections::BTreeMap, fmt, rc::Rc};

/// A failure whose last deterministic recipient is gone: a partner that went
/// away, a reply that could not be delivered, a view that had to be dropped.
/// None of these is the peer's own failure, so none ends the process.
#[derive(Debug)]
pub enum Notice {
	Activity {
		operation: String,
		cause: Box<dyn std::error::Error>,
	},
	/// What the serving loop says about partners and accepts.
	Partner(PartnerNotice),
	/// A failure the Host recorded because no caller was left to answer.
	Host(Box<glowcap::FailureEvent>),
	/// What the collection of stored records before opening says.
	Recovery(Recovery),
}

impl Notice {
	/// How the notice that stored records are being collected begins. The
	/// command that starts a session waits on a session that has said it.
	pub const COLLECTING: &str = "collecting stored records before accepting connections";
}

impl fmt::Display for Notice {
	fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
		match self {
			Self::Activity { operation, cause } => write!(f, "session {operation}: {cause}"),
			Self::Partner(notice) => notice.fmt(f),
			Self::Host(failure) => {
				write!(
					f,
					"{}: {} {}",
					failure.operation, failure.primary_name, failure.primary_message
				)?;
				if failure.dropped_before > 0 {
					write!(f, " ({} earlier failures were not kept)", failure.dropped_before)?;
				}
				Ok(())
			}
			Self::Recovery(Recovery::Collecting(bytes)) => {
				write!(f, "{}: {} MiB", Self::COLLECTING, bytes / (1024 * 1024))
			}
			Self::Recovery(Recovery::Failed(cause)) => write!(
				f,
				"startup collection failed and continues while the session runs: {cause}"
			),
		}
	}
}

/// Where notices go. The binary installs one that writes to stderr. A test
/// installs one that collects, so a silent drop is a failing assertion rather
/// than a line nobody reads.
pub type Report = Rc<dyn Fn(Notice)>;

/// The membership failures already told to the operator. Each realization
/// report carries every failure that still stands, so a failure is told when it
/// starts or its cause changes, and again only after it has cleared.
#[derive(Default)]
pub struct StandingFailures(BTreeMap<MembershipTarget, String>);

impl StandingFailures {
	pub fn report(&mut self, failures: &[(MembershipTarget, rooms_runtime::Error)], report: &Report) {
		let mut standing = BTreeMap::new();
		for (target, cause) in failures {
			let line = cause.to_string();
			if self.0.get(target) != Some(&line) {
				report(Notice::Activity {
					operation: format!("{target:?}"),
					cause: Box::new(cause.clone()),
				});
			}
			standing.insert(target.clone(), line);
		}
		self.0 = standing;
	}
}
