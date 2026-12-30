//! Identity inspection keeps the exact selected room behind source admission.
use super::{super::connection, *};
use rooms_application::content::session::workspace;

/// Answers whether a way in reaches the server a held room is on.
pub(in crate::session::managed::content) const ARRIVES_BESIDE: &str = "room-arrives-beside";

fn decoded(args: &[Argument]) -> Result<custody::Coordinate> {
	let [value] = args else {
		return Err(refuse("room identity takes one exact coordinate"));
	};
	custody::Coordinate::decode(text(value)?).map_err(|_| refuse("invalid room identity coordinate"))
}
/// The seat the session holds in a room. A seat exists however the member came
/// in, by link, by invitation, or by a listed name, so every member can ask
/// which room they stand in.
pub(super) fn coordinate(args: &[Argument]) -> Result<custody::Coordinate> {
	let coordinate = decoded(args)?;
	if coordinate.role != custody::Role::RoomSeat {
		return Err(refuse("room identity requires a room seat"));
	}
	Ok(coordinate)
}
/// Whether a room of the current intent holds `coordinate`, as its seat or as
/// its way in.
fn held(intent: &workspace::Intent, coordinate: custody::Coordinate) -> bool {
	intent.conversations.as_slice().iter().any(|row| {
		matches!(row, workspace::Conversation::Room(room)
			if room.seat.map(|key| custody::Coordinate::new(custody::Role::RoomSeat, key)) == Some(coordinate)
				|| room.entrance() == Some(coordinate))
	})
}
fn invited(intent: &workspace::Intent, coordinate: custody::Coordinate) -> bool {
	intent.invitations.as_slice().iter().any(|invitation| {
		matches!(invitation.authority, workspace::InvitationAuthority::RoomAccess(key)
			if custody::Coordinate::new(custody::Role::RoomAccess, key) == coordinate)
	})
}
/// What a room identity read takes: a seat or a way into a room, which says
/// which room it opens before anyone goes in by it.
fn identified(args: &[Argument]) -> Result<custody::Coordinate> {
	use custody::Role;
	let room = decoded(args)?;
	if !matches!(room.role, Role::RoomSeat | Role::RoomAccess | Role::AcceptedAccess) {
		return Err(refuse("room identity requires a room seat or a way into a room"));
	}
	Ok(room)
}
/// A way in that arrives for a room, before any row of it is saved.
enum Arriving<'a> {
	/// The held invitation it came as.
	Invited(custody::Coordinate),
	/// A link the caller opened, which the session does not hold yet.
	Opened(&'a Ref),
}
/// A room's seat or way in, and the way in to compare its server with.
struct Beside<'a> {
	held: custody::Coordinate,
	arriving: Arriving<'a>,
}
impl<'a> Beside<'a> {
	fn read(args: &'a [Argument]) -> Result<Self> {
		let [room, arriving] = args else {
			return Err(refuse("a room server comparison takes a held room and a way into one"));
		};
		Ok(Self {
			held: decoded(core::slice::from_ref(room))?,
			arriving: match arriving {
				Argument::Reference(opened) => Arriving::Opened(opened),
				invitation => Arriving::Invited(decoded(core::slice::from_ref(invitation))?),
			},
		})
	}
	fn invitation(&self) -> Option<custody::Coordinate> {
		match self.arriving {
			Arriving::Invited(coordinate) => Some(coordinate),
			Arriving::Opened(_) => None,
		}
	}
}
pub(super) fn admits(input: Invocation<'_>) -> Result<()> {
	if input.verb == ARRIVES_BESIDE {
		Beside::read(input.args).map(drop)
	} else {
		identified(input.args).map(drop)
	}
}
/// The references `input` resolves, or none when the current intent selects
/// one of them nowhere.
pub(super) fn selected(input: Invocation<'_>, intent: &workspace::Intent) -> Result<Vec<custody::Coordinate>> {
	if input.verb == ARRIVES_BESIDE {
		let asked = Beside::read(input.args)?;
		let known = held(intent, asked.held) && asked.invitation().is_none_or(|key| invited(intent, key));
		let both = core::iter::once(asked.held).chain(asked.invitation());
		return Ok(both.filter(|_| known).collect());
	}
	let room = identified(input.args)?;
	let known = held(intent, room) || invited(intent, room);
	Ok(known.then_some(room).into_iter().collect())
}
/// The seat when the current intent selects it in a room, or none when
/// it does not. A request can name a seat the session's current intent does
/// not select, so an unselected seat is an expected answer and not a refusal.
pub(super) fn selection(args: &[Argument], intent: &workspace::Intent) -> Result<Option<custody::Coordinate>> {
	let selected = coordinate(args)?;
	let held = intent.conversations.as_slice().iter().any(|row| matches!(row,
		workspace::Conversation::Room(room) if room.seat.is_some_and(|key| key.slot() == selected.key.slot() && key.generation() == selected.key.generation())
	));
	Ok(held.then_some(selected))
}
/// Select the live seat by conversation inside the session. Learning who is
/// present requires neither a workspace snapshot nor a disclosed seat.
pub(super) fn conversation(args: &[Argument]) -> Result<&str> {
	let [value] = args else {
		return Err(refuse("members takes one room conversation"));
	};
	workspace_id(value, "invalid room conversation")
}
/// One workspace row id, within the workspace id bound counted in the
/// UTF-16 units the page counts. Anything else is refused with `refusal`.
pub(in crate::session::managed::content) fn workspace_id<'a>(
	value: &'a Argument,
	refusal: &'static str,
) -> Result<&'a str> {
	let id = text(value)?;
	if id.is_empty() || id.encode_utf16().take(workspace::MAX_ID_UNITS + 1).count() > workspace::MAX_ID_UNITS {
		return Err(refuse(refusal));
	}
	Ok(id)
}
pub(super) fn members_selection(args: &[Argument], intent: &workspace::Intent) -> Result<Option<custody::Coordinate>> {
	Ok(intent
		.room(conversation(args)?)
		.and_then(|room| room.seat)
		.map(|seat| custody::Coordinate::new(custody::Role::RoomSeat, seat)))
}
fn resolve(
	call: &mut Call<'_>,
	input: Invocation<'_>,
	record: &records::Record,
	coordinate: custody::Coordinate,
) -> Result<Ref> {
	let field = record
		.custody
		.get(coordinate)
		.ok_or_else(|| refuse("room identity custody is absent"))?;
	records::reference(&field).resolve(call, input)
}
/// Whether a way into a room arrives from the server a held room's seat or way
/// in does. Any server can claim another's room identity, so a claim is taken
/// only beside this answer.
pub(in crate::session::managed::content) fn arrives_beside(
	host: &glowcap::Host,
	call: &mut Call<'_>,
	input: Invocation<'_>,
) -> Result<Argument> {
	let record = records::decode(input)?;
	if selected(input, &record.intent)?.is_empty() {
		return Ok(Argument::Boolean(false));
	}
	let asked = Beside::read(input.args)?;
	let held = resolve(call, input, &record, asked.held)?;
	let same = match asked.arriving {
		Arriving::Invited(coordinate) => {
			let arriving = resolve(call, input, &record, coordinate)?;
			connection::same_exporter(host, call, &held, &arriving)?
		}
		Arriving::Opened(arriving) => connection::same_exporter(host, call, &held, arriving)?,
	};
	Ok(Argument::Boolean(same))
}
/// One facade over the seat answers both identities: the manager's, and the
/// room's public digest a steward governs. A way in answers the manager's and
/// the seat it offers. What the intent does not select is answered with
/// `Void`.
pub(in crate::session::managed::content) fn invoke(call: &mut Call<'_>, input: Invocation<'_>) -> Result<Argument> {
	use rooms_application::room::{authority, queries};
	let record = records::decode(input)?;
	let room = identified(input.args)?;
	if selected(input, &record.intent)?.is_empty() {
		return Ok(Argument::Void);
	}
	let target = resolve(call, input, &record, room)?;
	let read = |verb| ReadMethod { verb, results: &[] };
	let second = if room.role == custody::Role::RoomSeat {
		authority::ROOM_IDENTITY
	} else {
		queries::OFFERS
	};
	let methods = [read(authority::MANAGED_IDENTITY), read(second)];
	call.disclose_reads_copying(&target, &[ReadInterface { methods: &methods }], 0)
		.map(Argument::Reference)
}
