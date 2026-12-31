//! One subscription's reply and local admission state. Arrival notification and
//! subscribe reply are independent. Both must finish before exposing a member.
use super::{attachment::AttachmentArgument, policy::MembershipKind};

pub use crate::protocol_data::{AWAY, LEAVE, SET_SUBJECT, STEP_OUT, SUBSCRIBE, TYPING};

/// Whether `verb` ends the seat it is sent to, whether its member gives the
/// seat up or means to return to it.
#[must_use]
pub fn ends_seat(verb: &str) -> bool {
	matches!(verb, LEAVE | STEP_OUT)
}
/// How long a member may pause mid-draft before their client says they
/// stopped typing.
pub const TYPING_IDLE_MS: u64 = 4_000;
/// How often a client says again that its member is still typing. Longer than
/// the pause, so a burst of a few seconds ends at its pause with no renewal.
pub const TYPING_RENEW_MS: u64 = 10_000;
/// How long a typing level lasts with no renewal. The room holds it this
/// long and a reader shows it this long, so a renewal arrives sooner. It
/// bounds only an indicator whose stop was lost: a stop, a line, and a
/// departure each end the level at once.
pub const TYPING_CLEAR_MS: u64 = 12_000;
/// How young a lease is while a repeated start is the same news. Half of what
/// a reader waits beyond a renewal, so a repeat the room did not relay and the
/// renewal after it both land inside the lease.
pub(crate) const TYPING_REPEAT_MS: u64 = (TYPING_CLEAR_MS - TYPING_RENEW_MS) / 2;
const _: () = assert!(TYPING_IDLE_MS < TYPING_RENEW_MS);
const _: () = assert!(TYPING_RENEW_MS < TYPING_CLEAR_MS);
const _: () = assert!(TYPING_REPEAT_MS > 0 && TYPING_REPEAT_MS + TYPING_RENEW_MS < TYPING_CLEAR_MS);
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Error {
	Answer,
	Ended,
	NoSubject,
	NoFiles,
	GoodbyeUnobserved,
}
impl core::fmt::Display for Error {
	fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
		f.write_str(match self {
			Self::Answer => "the room answered subscribe without one membership capability",
			Self::Ended => "this room membership has ended",
			Self::NoSubject => "this room did not hand over its subject authority",
			Self::NoFiles => "this room does not carry files",
			Self::GoodbyeUnobserved => "membership retired after the goodbye observation was cancelled",
		})
	}
}
impl core::error::Error for Error {}
/// Which room answered, as its `managedRoomIdentity`.
pub type Identity = crate::fields::Text<128, true>;
/// What `subscribe` answers: the seat every membership verb goes to, which
/// kind of seat it is, two facets the room hands over or withholds, and which
/// room it is, so a later way into the same room is known for one. A facet
/// withheld is a null in its slot, and a client that holds nothing
/// there draws no control for it: the subject authority for a participant in
/// a room that lets members set one, and the files facet, which `attach`
/// and `postFiles` go to, for a room that can hold the bytes at all.
pub struct Seat<C> {
	pub reference: C,
	pub kind: MembershipKind,
	pub subject: Option<C>,
	pub files: Option<C>,
	pub identity: Identity,
}
pub fn read_answer<A: AttachmentArgument>(args: &[A]) -> Result<Seat<A::Capability>, Error> {
	if args.len() != 5 {
		return Err(Error::Answer);
	}
	let reference = args[0].capability().ok_or(Error::Answer)?;
	let kind = args[1].text().and_then(MembershipKind::parse).ok_or(Error::Answer)?;
	let facet = |at: usize| {
		if args[at].is_null() {
			Ok(None)
		} else {
			args[at].capability().map(|c| Some(c.clone())).ok_or(Error::Answer)
		}
	};
	Ok(Seat {
		reference: reference.clone(),
		kind,
		subject: facet(2)?,
		files: facet(3)?,
		identity: args[4]
			.text()
			.and_then(|identity| Identity::new(identity.into()))
			.ok_or(Error::Answer)?,
	})
}
pub struct Membership<C> {
	seat: Option<Seat<C>>,
	arrived: bool,
	ended: bool,
}
impl<C> Default for Membership<C> {
	fn default() -> Self {
		Self::new()
	}
}
impl<C> Membership<C> {
	pub fn new() -> Self {
		Self {
			seat: None,
			arrived: false,
			ended: false,
		}
	}
	pub fn accept(&mut self, seat: Seat<C>) -> Result<(), Error> {
		if self.ended || self.seat.is_some() {
			return Err(Error::Ended);
		}
		self.seat = Some(seat);
		Ok(())
	}
	pub fn arrived(&mut self) {
		if !self.ended {
			self.arrived = true;
		}
	}
	pub fn ready(&self) -> bool {
		self.arrived && self.seat.is_some() && !self.ended
	}
	pub fn ended(&self) -> bool {
		self.ended
	}
	pub fn seat(&self) -> Result<&Seat<C>, Error> {
		self.seat.as_ref().filter(|_| !self.ended).ok_or(Error::Ended)
	}
	/// Retire before any external goodbye. The caller retains just the exact
	/// old seat needed for that courtesy. A replacement can never be addressed.
	pub fn retire(&mut self) -> Option<Seat<C>> {
		self.ended = true;
		self.seat.take()
	}
}

/// Maximum UTF-16 length of a member's away reason across room adapters.
pub const MAX_AWAY: usize = 120;

/// Why `why` may not be an away reason, or none when it may.
pub fn away_refusal(why: &str) -> Option<alloc::string::String> {
	(why.encode_utf16().count() > MAX_AWAY)
		.then(|| alloc::format!("an away reason may be at most {MAX_AWAY} characters"))
}
