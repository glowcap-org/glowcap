//! Identity inspection keeps the exact selected room behind source admission.
use super::*;
use rooms_application::content::session::workspace;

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
/// What a room identity read takes: a seat, or a way into a room. A way in says
/// which room it opens before anyone goes in by it.
pub(super) fn identified(args: &[Argument]) -> Result<custody::Coordinate> {
	let coordinate = decoded(args)?;
	match coordinate.role {
		custody::Role::RoomSeat | custody::Role::RoomAccess | custody::Role::AcceptedAccess => Ok(coordinate),
		_ => Err(refuse("room identity requires a room seat or a way into a room")),
	}
}
/// The seat or way in when a room or an invitation of the current intent
/// selects it, or none when neither does.
pub(super) fn identified_selection(
	args: &[Argument],
	intent: &workspace::Intent,
) -> Result<Option<custody::Coordinate>> {
	let selected = identified(args)?;
	let held = intent.conversations.as_slice().iter().any(|row| {
		matches!(row, workspace::Conversation::Room(room)
			if room.seat.map(|key| custody::Coordinate::new(custody::Role::RoomSeat, key)) == Some(selected)
				|| room.entrance() == Some(selected))
	}) || intent.invitations.as_slice().iter().any(|invitation| {
		matches!(invitation.authority, workspace::InvitationAuthority::RoomAccess(key)
			if custody::Coordinate::new(custody::Role::RoomAccess, key) == selected)
	});
	Ok(held.then_some(selected))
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
/// One facade over the seat answers both identities: the manager's, and the
/// room's public digest a steward governs. A way in answers the manager's
/// alone. What the intent does not select is answered with `Void`.
pub(super) fn invoke(call: &mut Call<'_>, input: Invocation<'_>) -> Result<Argument> {
	let record = records::decode(input)?;
	let Some(coordinate) = identified_selection(input.args, &record.intent)? else {
		return Ok(Argument::Void);
	};
	let field = record
		.custody
		.get(coordinate)
		.ok_or_else(|| refuse("room identity custody is absent"))?;
	let target = records::reference(&field).resolve(call, input)?;
	let methods = [
		ReadMethod {
			verb: rooms_application::room::authority::MANAGED_IDENTITY,
			results: &[],
		},
		ReadMethod {
			verb: rooms_application::room::authority::ROOM_IDENTITY,
			results: &[],
		},
	];
	let answers = if coordinate.role == custody::Role::RoomSeat {
		&methods[..]
	} else {
		&methods[..1]
	};
	call.disclose_reads_copying(&target, &[ReadInterface { methods: answers }], 0)
		.map(Argument::Reference)
}
