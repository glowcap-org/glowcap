//! Test-only faults of the session process. With the `test-support` feature,
//! `GLOWCAP_ROOMS_SESSION_FAULT=<point>` arms one point of [`SessionFault`],
//! read once per process. An observation point fires on the first request of
//! its kind, `<point>@<n>` fires on the nth, and `<point>@*` on every one. A
//! value that names no point, or gives a reach to a point that counts none,
//! stops the process at its first read, because a typo would otherwise arm
//! nothing and pass. A build without the feature arms nothing: [`armed`]
//! answers none. The session's process tests set the variable, and both the
//! runtime and the services crate ask this one table, so the variable has one
//! grammar.

use rooms_application::session::effect::Reply;

/// What an executing request does, as the observation points name it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Observed {
	/// It posts a line.
	Line,
	/// It has a Line outcome ready to settle.
	LineSettlement,
	/// It edits a line that is already posted.
	Edit,
	/// It opens a direct conversation.
	Open,
}

macro_rules! points {
	($($(#[$doc:meta])* $variant:ident = $name:literal,)*) => {
		/// The points a session process test can arm. The name is what the
		/// variable carries.
		#[derive(Clone, Copy, Debug, PartialEq, Eq)]
		pub enum SessionFault {
			$($(#[$doc])* $variant,)*
		}

		#[cfg(feature = "test-support")]
		impl SessionFault {
			const ALL: &'static [Self] = &[$(Self::$variant,)*];

			fn name(self) -> &'static str {
				match self {
					$(Self::$variant => $name,)*
				}
			}
		}
	};
}

points! {
	/// The original first return capability arrives but the owner has not yet installed it.
	HoldReciprocalRoute = "hold-reciprocal-route",
	/// The session process ends after saving the issue's place, before issuing.
	AfterIssueReservation = "after-issue-reservation",
	/// The session process ends between issuing an access and saving its
	/// control.
	AfterIssue = "after-issue",
	/// The workspace for saving an issued control cannot be read.
	FailAccessSave = "fail-access-save",
	/// The observation of a posted line expires at once, as the observation
	/// deadline does, so its executor pauses and keeps its receipt place.
	ExpireLineObservation = "expire-line-observation",
	/// The executor pauses before submitting the first line settlement.
	PauseLineSettlement = "pause-line-settlement",
	/// The observation of a line's edit expires at once, in the same way.
	ExpireEditObservation = "expire-edit-observation",
	/// The observation of a direct-message open expires at once, in the same
	/// way.
	ExpireOpenObservation = "expire-open-observation",
	/// Every line's settlement commits, and its executor then pauses as if the
	/// settlement's answer had missed its deadline.
	LateLineSettlements = "late-line-settlements",
	/// As [`Self::LateLineSettlements`], and no admission retires a settled
	/// job, so only a release of its receipt can.
	LateLineSettlementsHeld = "late-line-settlements-held",
	/// Hold room seat acquisition until a post reaches its admission fence.
	RoomPostBeforeSeat = "room-post-before-seat",
	/// Every append of an upload's fill takes [`UPLOAD_WRITE_DELAY_MS`] before
	/// it is sent, as a slow room does.
	SlowUploadWrites = "slow-upload-writes",
	/// Every read of a direct upload's copy comes back one byte short, as a
	/// broken source's does.
	ShortDirectCopy = "short-direct-copy",
	/// The wait for a direct upload's copy expires at once, as a slow
	/// source's does.
	ExpireDirectCopy = "expire-direct-copy",
}

#[cfg(feature = "test-support")]
static ROOM_POST: tokio::sync::Notify = tokio::sync::Notify::const_new();

#[cfg(feature = "test-support")]
pub(crate) async fn before_room_seat() {
	if armed() == Some(SessionFault::RoomPostBeforeSeat) {
		ROOM_POST.notified().await;
	}
}

pub(crate) fn room_post_waited() {
	#[cfg(feature = "test-support")]
	if armed() == Some(SessionFault::RoomPostBeforeSeat) {
		ROOM_POST.notify_one();
	}
}

/// How long one append waits while [`SessionFault::SlowUploadWrites`] is armed.
pub const UPLOAD_WRITE_DELAY_MS: u64 = 6_000;

/// How long the next append of an upload's fill waits, while
/// [`SessionFault::SlowUploadWrites`] is armed.
pub(crate) fn upload_write_delay_ms() -> Option<u64> {
	(armed() == Some(SessionFault::SlowUploadWrites)).then_some(UPLOAD_WRITE_DELAY_MS)
}

/// Whether [`SessionFault::ShortDirectCopy`] is armed.
pub(crate) fn shortens_direct_copy() -> bool {
	armed() == Some(SessionFault::ShortDirectCopy)
}

/// Whether [`SessionFault::ExpireDirectCopy`] is armed.
pub(crate) fn expires_direct_copy() -> bool {
	armed() == Some(SessionFault::ExpireDirectCopy)
}

/// Which requests of an observation point's kind it fires on.
#[cfg(feature = "test-support")]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Reach {
	Nth(u32),
	Every,
}

#[cfg(feature = "test-support")]
impl SessionFault {
	/// The request an observation point expires, and none for any other point.
	fn observes(self) -> Option<Observed> {
		match self {
			Self::ExpireLineObservation => Some(Observed::Line),
			Self::PauseLineSettlement => Some(Observed::LineSettlement),
			Self::ExpireEditObservation => Some(Observed::Edit),
			Self::ExpireOpenObservation => Some(Observed::Open),
			_ => None,
		}
	}
}

/// The point and the reach a value of the variable names. Only an
/// observation point takes a reach.
#[cfg(feature = "test-support")]
fn parse(value: &str) -> Option<(SessionFault, Reach)> {
	let (name, reach) = match value.split_once('@') {
		None => (value, None),
		Some((name, "*")) => (name, Some(Reach::Every)),
		Some((name, nth)) => (name, Some(Reach::Nth(nth.parse().ok().filter(|nth| *nth > 0)?))),
	};
	let point = *SessionFault::ALL.iter().find(|point| point.name() == name)?;
	if reach.is_some() && point.observes().is_none() {
		return None;
	}
	Some((point, reach.unwrap_or(Reach::Nth(1))))
}

/// The armed point and its reach, read from the variable once.
#[cfg(feature = "test-support")]
fn armed_reach() -> Option<(SessionFault, Reach)> {
	static ARMED: std::sync::OnceLock<Option<(SessionFault, Reach)>> = std::sync::OnceLock::new();
	*ARMED.get_or_init(|| {
		let value = std::env::var_os("GLOWCAP_ROOMS_SESSION_FAULT")?;
		match value.to_str().and_then(parse) {
			Some(armed) => Some(armed),
			None => panic!("GLOWCAP_ROOMS_SESSION_FAULT names no session fault point: {value:?}"),
		}
	})
}

/// The armed point.
#[cfg(feature = "test-support")]
pub fn armed() -> Option<SessionFault> {
	armed_reach().map(|(point, _)| point)
}

/// The armed point. A build without `test-support` arms none.
#[cfg(not(feature = "test-support"))]
pub fn armed() -> Option<SessionFault> {
	None
}

/// Whether the observation of an executing request expires at once: the
/// armed observation point names what the request does, and its reach names
/// this one of the process's requests of that kind.
#[cfg(feature = "test-support")]
pub(crate) fn expires_observation(observed: Option<Observed>) -> bool {
	let Some((point, reach)) = armed_reach() else {
		return false;
	};
	if observed.is_none() || point.observes() != observed {
		return false;
	}
	static SEEN: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(0);
	let seen = SEEN.fetch_add(1, std::sync::atomic::Ordering::SeqCst).saturating_add(1);
	match reach {
		Reach::Every => true,
		Reach::Nth(nth) => seen == nth,
	}
}

/// No observation expires early in a build without `test-support`.
#[cfg(not(feature = "test-support"))]
pub(crate) fn expires_observation(_observed: Option<Observed>) -> bool {
	false
}
/// Whether an executor whose settlement of a request answering `reply` has
/// just committed pauses as if that answer came late: every line's while
/// [`SessionFault::LateLineSettlements`] is armed.
pub(crate) fn settles_late(reply: Reply) -> bool {
	reply == Reply::Line
		&& matches!(
			armed(),
			Some(SessionFault::LateLineSettlements | SessionFault::LateLineSettlementsHeld)
		)
}
/// Whether admissions leave a paused job whose receipt settled, so that only
/// a release retires it: while [`SessionFault::LateLineSettlementsHeld`] is
/// armed.
pub(crate) fn holds_settled_retirement() -> bool {
	armed() == Some(SessionFault::LateLineSettlementsHeld)
}

/// The process proof releases this single receiver's handoff independently
/// of its other conversations and the bot attached to the session.
#[cfg(feature = "test-support")]
pub(crate) async fn hold_reciprocal(platform: &impl rooms_glowcap::client::Deadline) {
	if armed() == Some(SessionFault::HoldReciprocalRoute)
		&& let Some(path) = std::env::var_os("GLOWCAP_ROOMS_TEST_ROUTE_LATCH")
	{
		while std::path::Path::new(&path).exists() {
			platform.within(20, std::future::pending::<()>()).await;
		}
	}
}
