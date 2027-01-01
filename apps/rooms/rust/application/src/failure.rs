//! Stable Rooms failure codes inside a binding's broken-promise reason.
use alloc::{format, string::String};
use core::fmt;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Retry {
	Never,
	AfterRequestChange,
	AfterStateChange,
	AfterRequestOrStateChange,
	Soon,
}
impl Retry {
	pub const fn wire(self) -> &'static str {
		match self {
			Self::Never => "never",
			Self::AfterRequestChange => "after-request-change",
			Self::AfterStateChange => "after-state-change",
			Self::AfterRequestOrStateChange => "after-request-or-state-change",
			Self::Soon => "soon",
		}
	}
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Definition {
	pub code: FailureCode,
	pub subject: &'static str,
	pub retry: Retry,
	pub summary: &'static str,
	pub action: Option<&'static str>,
}

macro_rules! codes {
	($($variant:ident => ($wire:literal, $subject:literal, $retry:ident, $summary:literal, $action:expr)),+ $(,)?) => {
		#[derive(Clone, Copy, Debug, PartialEq, Eq)]
		pub enum FailureCode { $($variant),+ }
		impl FailureCode {
			pub const fn wire(self) -> &'static str { match self { $(Self::$variant => $wire),+ } }
			pub fn parse(value: &str) -> Option<Self> { match value { $($wire => Some(Self::$variant)),+, _ => None } }
			pub const fn definition(self) -> Definition { match self { $(Self::$variant => Definition {
				code: Self::$variant,
				subject: $subject,
				retry: Retry::$retry,
				summary: $summary,
				action: $action,
			}),+ } }
		}
		pub const DEFINITIONS: &[Definition] = &[$(FailureCode::$variant.definition()),+];
	};
}

codes! {
	RateLimited => ("rate-limited", "operation", Soon, "This action is temporarily rate limited.", Some("Wait for the retry time before trying again.")),
	AdmissionBusy => ("admission-busy", "server", Soon, "This server is handling as much work as it can.", Some("Try again in a moment.")),
	RoomJoining => ("room-joining", "room", AfterStateChange, "This session is still joining the room.", Some("Try again once it has joined.")),
	ReceiptsFull => ("receipts-full", "session", AfterStateChange, "This session is holding as many unfinished requests as it can.", Some("Try again once one of them finishes or is given up.")),
	NoServer => ("no-server", "server", AfterStateChange, "This page has no Rooms server to reach through.", Some("Choose one in Settings, under Connection.")),
	RequestTooLarge => ("request-too-large", "operation", AfterRequestChange, "This request exceeds its work allowance.", Some("Reduce the request before trying again.")),
	NickTaken => ("nick-taken", "nickname", AfterRequestChange, "Somebody already has that name.", Some("Pick another.")),
	IrcNickTaken => ("irc-nick-taken", "nickname", AfterRequestChange, "That nickname is in use on IRC right now.", Some("Pick another. One IRC account can be online under several nicknames.")),
	IrcNickChanged => ("irc-nick-changed", "nickname", AfterRequestChange, "IRC gave you a different nickname than the one you chose.", Some("Pick another, or log in if that one is registered to you.")),
	IrcLoginRefused => ("irc-login-refused", "nickname", AfterRequestChange, "IRC didn't accept that account and password.", Some("Check both, then try again.")),
	NoSuchRoom => ("no-such-room", "room", AfterStateChange, "That room isn't open.", Some("If you followed a link, ask whoever sent it for a current one.")),
	InvitationEnded => ("invitation-ended", "room", AfterStateChange, "This invitation was already used or has ended.", Some("Ask whoever invited you for a new one.")),
	RoomExists => ("room-exists", "room", AfterRequestChange, "A room here already has that name.", Some("Go to that one, or pick a different name.")),
	RoomTooLong => ("room-too-long", "room", AfterRequestChange, "That room name is too long.", None),
	TooManyDirects => ("too-many-directs", "session", AfterStateChange, "You have as many direct messages open as this connection allows.", Some("Close one first.")),
	TooManyRooms => ("too-many-rooms", "session", AfterStateChange, "You're in as many rooms as this connection allows.", Some("Leave one first.")),
	RoomFull => ("room-full", "room", AfterStateChange, "That room is full.", Some("Try again when somebody leaves.")),
	TooManyPeeredRooms => ("too-many-peered-rooms", "directory", AfterStateChange, "This server is listing as many rooms from elsewhere as it can.", Some("Release one first.")),
	RoomLinksFull => ("room-links-full", "directory", AfterStateChange, "This server can't make any more room links.", Some("Rooms that already have one still work.")),
	NotSteward => ("not-steward", "room-authority", AfterStateChange, "You don't manage this room.", Some("Whoever opened it does, and once that authority is revoked it doesn't come back.")),
	PeerOffline => ("peer-offline", "member", AfterStateChange, "Nobody is here under that name right now.", None),
	MemberUnreachable => ("member-unreachable", "member", AfterStateChange, "Rooms couldn't reach that member.", Some("Try again once they're online.")),
	PeerUnreachable => ("peer-unreachable", "peer", AfterStateChange, "Rooms couldn't reach the other side.", Some("Try again once it's back online.")),
	TransportNotDialed => ("transport-not-dialed", "address", AfterStateChange, "That address uses a transport this session doesn't dial.", Some("Start this session with that transport, or ask for an address on one it has.")),
	IntroductionRefused => ("introduction-refused", "member", AfterStateChange, "That member's side turned the conversation down.", None),
	IntroductionTimedOut => ("introduction-timed-out", "member", AfterStateChange, "That member didn't answer in time.", Some("Try again once they are ready to receive messages.")),
	DirectNotAccepted => ("direct-not-accepted", "direct-conversation", AfterRequestChange, "This conversation is closed on their side.", Some("Start a new one to reach them.")),
	DeliveryUncertain => ("delivery-uncertain", "message", AfterStateChange, "Nobody can say yet whether this reached them.", Some("Wait for the conversation to catch up before sending it again.")),
	NotRegistered => ("not-registered", "directory-registration", AfterRequestChange, "You haven't picked a name here yet.", None),
	JoinUncertain => ("join-uncertain", "membership", AfterStateChange, "Nobody can say whether you joined this room.", Some("Choose Retry joining to join it again.")),
	AnswerUnreadable => ("answer-unreadable", "server", AfterStateChange, "This server answered in a way this version of Rooms can't read.", Some("Update both to the same version, then try again.")),
	RegistrationUncertain => ("registration-uncertain", "directory-registration", AfterStateChange, "Nobody can say whether this directory registered your name.", Some("Choose Retry connection to register it again.")),
	DirectUncertain => ("direct-uncertain", "direct-conversation", AfterStateChange, "Nobody can say whether this direct conversation opened.", Some("Choose Reconnect to open it again.")),
	NotRoomMember => ("not-room-member", "membership", AfterRequestChange, "You're no longer in that room.", Some("Join it again to keep talking.")),
	ReadOnlyMembership => ("read-only-membership", "membership", AfterStateChange, "You can read this room but not post in it.", None),
	WorkspaceRevisionChanged => ("workspace-revision-changed", "workspace", AfterStateChange, "This session changed while you were saving.", Some("Nothing was applied. Reload this session, then try again.")),
	WorkspaceRefused => ("workspace-refused", "workspace", AfterStateChange, "This session can't hold that change.", Some("Nothing was applied. Reload the page, then try again.")),
	WorkspaceAlreadyOpen => ("workspace-already-open", "workspace", AfterStateChange, "This workspace is already open in another tab.", Some("Close its other tab, then choose Resume workspace.")),
	RoomRetired => ("room-retired", "room", Never, "That room is gone.", Some("A room with the same name now is a different room.")),
	NickTooLong => ("nick-too-long", "nickname", AfterRequestChange, "That name is too long.", None),
	NickNeeded => ("nick-needed", "nickname", AfterRequestChange, "You need a name here first.", Some("Choose one, then try again.")),
	NickNotAllowed => ("nick-not-allowed", "nickname", AfterRequestChange, "That name isn't allowed.", Some("Pick another.")),
	NotYourLocator => ("not-your-locator", "directory-registration", AfterRequestChange, "That address isn't yours.", Some("Rooms only accepts an address that belongs to this connection.")),
	BadAttachment => ("bad-attachment", "message", AfterRequestChange, "That message wasn't posted.", Some("Remove the unsupported attachment data and try again.")),
	AttachmentRefused => ("attachment-refused", "attachment", AfterRequestChange, "That file wasn't accepted.", Some("Use a smaller file, or try again after pending uploads finish.")),
	UploadIncomplete => ("upload-incomplete", "attachment", AfterRequestChange, "That upload didn't finish, or exceeded its declared size.", Some("Upload it again.")),
	BlobExpired => ("blob-expired", "attachment", Never, "That file is gone.", Some("Ask the sender to share it again.")),
	ListenerUnsupported => ("listener-unsupported", "listener", AfterStateChange, "This server can't listen on that transport.", Some("Install and configure that transport before trying again.")),
	ListenerServing => ("listener-serving", "listener", Never, "This page arrived on that listener.", Some("Use another administration path before taking it down.")),
	ListenerTransportHeld => ("listener-transport-held", "listener", AfterStateChange, "This server already has a listener on that transport.", Some("Take that listener down first.")),
	AlreadyGone => ("already-gone", "operation", Never, "That was already gone.", Some("There is nothing left to do.")),
	NoSuchListener => ("no-such-listener", "listener", AfterRequestChange, "There's no listener by that name.", None),
	NoRoomManagers => ("no-room-managers", "room-authority", AfterRequestChange, "This server doesn't hand out room management.", Some("Open the room without requesting management.")),
	SessionUnreachable => ("session-unreachable", "session-peer", AfterStateChange, "Rooms couldn't reach the session this link opens.", Some("Check that the device or server keeping it is still running, then try again.")),
	SessionRequestTimedOut => ("session-request-timed-out", "session-peer", Soon, "The session didn't answer that request in time.", Some("Try again in a moment.")),
	SessionNotReachedYet => ("session-not-reached-yet", "session-peer", Soon, "Rooms ran out of time before it could reach the session.", Some("Try again in a moment.")),
	SessionCapabilityGone => ("session-capability-gone", "session-capability", AfterRequestChange, "This session link no longer works.", Some("Ask for a current one.")),
	SessionIsOwn => ("session-is-own", "session-capability", AfterRequestChange, "This link opens the session this browser keeps.", Some("Use it on another device.")),
	SessionRestorationFailed => ("session-restoration-failed", "session-capability", AfterStateChange, "Rooms couldn't restore the saved session link.", Some("Check that the session is running. If it was reset, attach its new session link.")),
	SavedTransportUnavailable => ("saved-transport-unavailable", "saved-address", AfterStateChange, "The saved address uses a transport this session can't reach.", Some("Enter its current address again, or start the session with a transport that reaches it.")),
	SessionPeerUnverified => ("session-peer-unverified", "session-peer", AfterRequestChange, "The session answered, but this browser couldn't confirm it is the one the link names.", Some("Try again with a link the session shows now.")),
	SessionStateUnreadable => ("session-state-unreadable", "session-state", Never, "This session's saved data is in a form this version of Rooms can't read.", Some("Start a new session in its place.")),
	ActivityCursorStale => ("activity-cursor-stale", "session-activity", AfterRequestOrStateChange, "The session restarted since Rooms last read its activity.", Some("Open the session again to read what it holds now.")),
	LiveObjectPaused => ("live-object-paused", "live-object", AfterStateChange, "Whoever shares this has paused it.", Some("It picks up again when they resume.")),
	LiveObjectGone => ("live-object-gone", "live-object", Never, "This is no longer shared.", Some("Ask whoever shared it to share it again.")),
	LiveControlRefused => ("live-control-refused", "live-object", AfterStateChange, "Whoever shares this turned that down.", None),
	ThreadDraftsFull => ("thread-drafts-full", "workspace", AfterStateChange, "This room is keeping a draft for as many of its threads as it can.", Some("Send or clear a draft in another of its threads, then retry this one.")),
	ThreadNotOpen => ("thread-not-open", "thread", AfterStateChange, "That thread isn't open in this room right now.", Some("Mention the bot in the main chat. Its answer opens the thread again.")),
	ActRefused => ("act-refused", "thread", AfterRequestChange, "That act wasn't accepted.", Some("An act goes in a thread, names a known verb, and is never edited.")),
	LinkPreviewInvalidUrl => ("link-preview-invalid-url", "link-preview", AfterRequestChange, "That address can't be previewed.", Some("Use a public HTTP or HTTPS address without embedded credentials.")),
	LinkPreviewAddressBlocked => ("link-preview-address-blocked", "link-preview", AfterRequestChange, "Rooms won't connect to that address for a preview.", Some("Link previews can reach only public internet addresses, never this server or its private network.")),
	LinkPreviewDnsFailed => ("link-preview-dns-failed", "link-preview", Soon, "The preview service couldn't find that site.", Some("Retry if its address is temporarily unavailable.")),
	LinkPreviewUnreachable => ("link-preview-unreachable", "link-preview", Soon, "The preview service couldn't reach that site.", Some("Retry when the site is available.")),
	LinkPreviewTimedOut => ("link-preview-timed-out", "link-preview", Soon, "That site took too long to answer the preview request.", Some("Retry when it is responding again.")),
	LinkPreviewRedirectRefused => ("link-preview-redirect-refused", "link-preview", AfterRequestOrStateChange, "That site's redirect couldn't be followed safely.", Some("Open the link directly, or retry after the site fixes its redirect.")),
	LinkPreviewHttpRefused => ("link-preview-http-refused", "link-preview", AfterStateChange, "That site refused the preview request.", Some("The link still works as written; retry if the site changes.")),
	LinkPreviewContentUnsupported => ("link-preview-content-unsupported", "link-preview", AfterStateChange, "That address isn't an HTML page or supported preview image.", None),
	LinkPreviewTooLarge => ("link-preview-too-large", "link-preview", AfterStateChange, "That page or image is too large to preview safely.", None),
	LinkPreviewMetadataMissing => ("link-preview-metadata-missing", "link-preview", AfterStateChange, "That page doesn't publish useful preview details.", None),
	LinkPreviewBusy => ("link-preview-busy", "link-preview", Soon, "The preview service is handling as many requests as it can.", Some("Try again in a moment. The link itself is still available.")),
	LinkPreviewFailed => ("link-preview-failed", "link-preview", Soon, "Rooms couldn't build that link preview.", Some("Retry once. The link itself is still available.")),
}

impl FailureCode {
	/// The one line a peer reads for this code, which `Failure::parse` reads
	/// back: the wire code, a colon and a space, then the detail.
	pub fn line(self, detail: impl fmt::Display) -> String {
		format!("{}: {detail}", self.wire())
	}
	/// The codes an admission owner refuses with before it starts the work.
	/// A session's full receipt window is one: it refuses a request before it
	/// holds any receipt for it. A workspace it cannot hold is another, because
	/// one transaction checks and saves it.
	pub fn admission(self) -> bool {
		matches!(
			self,
			Self::RateLimited
				| Self::AdmissionBusy
				| Self::RoomJoining
				| Self::ReceiptsFull
				| Self::RequestTooLarge
				| Self::WorkspaceRefused
		)
	}
	/// Whether this code names a failure to reach a peer, a member, or the
	/// attached session. Where this side wrote it, time clears it.
	pub const fn reach(self) -> bool {
		matches!(
			self,
			Self::PeerUnreachable | Self::MemberUnreachable | Self::SessionUnreachable
		)
	}
}

/// The runtime refuses a stale base before admission. The failure code lets
/// the caller distinguish this unchanged workspace from an uncertain outcome.
pub fn stale_workspace() -> String {
	FailureCode::WorkspaceRevisionChanged.line("the command's base revision is not current")
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Failure<'a> {
	pub code: FailureCode,
	pub detail: &'a str,
}

impl<'a> Failure<'a> {
	/// Only the canonical throttling carrier can select a bounded retry delay.
	pub fn retry_advice(self) -> Option<crate::admission::RetryAdvice> {
		if self.code != FailureCode::RateLimited {
			return None;
		}
		crate::admission::RetryAdvice::parse(self.detail)
	}
	/// Rooms admission refusals precede external effects. Only validated advice
	/// makes a throttling carrier such evidence. Arbitrary diagnostics do not.
	pub fn refused_before_dispatch(self) -> bool {
		match self.code {
			FailureCode::RateLimited => self.retry_advice().is_some(),
			code => code.admission(),
		}
	}
	/// Read only the head segment of a Rooms protocol refusal. Diagnostic
	/// wrappers and code-shaped detail cannot select a failure code.
	pub fn parse(reason: &'a str) -> Option<Self> {
		let (segment, detail) = reason.split_once(": ").unwrap_or((reason, ""));
		FailureCode::parse(segment).map(|code| Self { code, detail })
	}
}

/// `reason` for a reader who sees it as written, such as a note in a room. A
/// coded one becomes the code's own sentences, and any other stays as it is.
pub fn said(reason: &str) -> String {
	let Some(Failure { code, .. }) = Failure::parse(reason) else {
		return reason.into();
	};
	let Definition { summary, action, .. } = code.definition();
	match action {
		Some(action) => format!("{summary} {action}"),
		None => summary.into(),
	}
}

impl fmt::Display for Failure<'_> {
	fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
		write!(f, "{}: {}", self.code.wire(), self.detail)
	}
}

/// Application failure details crossing retained queues or broken promises.
/// Borrow the bounded UTF-8 prefix so callers choose whether retention is needed.
pub const MAX_REASON_BYTES: usize = 4096;
pub fn reason_prefix(reason: &str) -> &str {
	let end = reason
		.char_indices()
		.map(|(at, c)| at + c.len_utf8())
		.take_while(|&end| end <= MAX_REASON_BYTES)
		.last()
		.unwrap_or(0);
	reason.split_at_checked(end).map_or("", |(head, _)| head)
}

#[cfg(test)]
mod tests {
	use super::*;

	#[test]
	fn a_coded_line_reads_back_as_its_failure() {
		for definition in DEFINITIONS {
			let detail = format!("detail for {}", definition.code.wire());
			let line = definition
				.code
				.line(format_args!("detail for {}", definition.code.wire()));
			assert_eq!(
				Failure::parse(&line),
				Some(Failure {
					code: definition.code,
					detail: &detail,
				})
			);
			assert_eq!(
				line,
				format!(
					"{}",
					Failure {
						code: definition.code,
						detail: &detail
					}
				)
			);
		}
	}

	#[test]
	fn a_reader_sees_a_coded_reason_as_its_sentences() {
		assert_eq!(
			said(&FailureCode::IrcLoginRefused.line("904")),
			"IRC didn't accept that account and password. Check both, then try again."
		);
		assert_eq!(said("IRC server closed: bye"), "IRC server closed: bye");
	}

	#[test]
	fn parses_only_the_owned_code_position() {
		assert_eq!(
			Failure::parse("nick-taken: alice"),
			Some(Failure {
				code: FailureCode::NickTaken,
				detail: "alice",
			})
		);
		for diagnostic in [
			"glowcap error -14: nick-taken: alice",
			"glowcap error -12: glowcap error -8: no-server: none chosen",
			"glowcap error -12: ExporterUnreachable: glowcap error -8: peer-offline: none opened",
			"ExporterUnreachable: rate-limited: retry-after-ms=1; scope=introduction; owner=session",
		] {
			assert_eq!(
				Failure::parse(diagnostic),
				None,
				"diagnostics cannot name a Rooms refusal"
			);
		}
		assert_eq!(Failure::parse("transport: nick-taken: alice"), None);
		assert_eq!(
			Failure::parse("blob-expired: nick-taken: alice"),
			Some(Failure {
				code: FailureCode::BlobExpired,
				detail: "nick-taken: alice",
			})
		);
	}

	#[test]
	fn rejects_an_unrecognised_or_malformed_wrapper() {
		assert_eq!(Failure::parse("glowcap error nope: nick-taken: alice"), None);
		assert_eq!(Failure::parse("glowcap error +14: nick-taken: alice"), None);
		assert_eq!(Failure::parse("prefix glowcap error -14: nick-taken: alice"), None);
	}

	#[test]
	fn a_refused_workspace_is_known_to_have_saved_nothing() {
		let line = FailureCode::WorkspaceRefused.line("two open rows reach one member");
		assert!(Failure::parse(&line).unwrap().refused_before_dispatch());
	}

	#[test]
	fn every_definition_has_one_round_tripping_code() {
		for (index, definition) in DEFINITIONS.iter().enumerate() {
			assert_eq!(FailureCode::parse(definition.code.wire()), Some(definition.code));
			assert!(
				DEFINITIONS[..index]
					.iter()
					.all(|prior| prior.code.wire() != definition.code.wire()),
				"duplicate Rooms failure code {}",
				definition.code.wire()
			);
		}
	}
}
