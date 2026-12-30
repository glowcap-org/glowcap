//! Identity inspection keeps the exact selected room behind source admission.
use super::{super::connection, *};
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
/// What a room identity read takes: a seat or a way into a room, which says
/// which room it opens before anyone goes in by it, and optionally the seat or
/// directory whose server it has to arrive from.
pub(super) struct Identified {
	room: custody::Coordinate,
	beside: Option<custody::Coordinate>,
}
impl Identified {
	pub(super) fn read(args: &[Argument]) -> Result<Self> {
		use custody::Role;
		let (room, beside) = match args {
			[room] => (room, None),
			[room, beside] => (room, Some(decoded(core::slice::from_ref(beside))?)),
			_ => return Err(refuse("room identity takes one coordinate and at most one beside it")),
		};
		let room = decoded(core::slice::from_ref(room))?;
		if !matches!(room.role, Role::RoomSeat | Role::RoomAccess | Role::AcceptedAccess) {
			return Err(refuse("room identity requires a room seat or a way into a room"));
		}
		if beside.is_some_and(|beside| !matches!(beside.role, Role::RoomSeat | Role::DirectoryAccess)) {
			return Err(refuse("room identity is read beside a room seat or a directory"));
		}
		Ok(Self { room, beside })
	}
	/// The references this read resolves, or none when the current intent
	/// selects either of them nowhere.
	pub(super) fn selected(&self, intent: &workspace::Intent) -> Option<impl Iterator<Item = custody::Coordinate>> {
		let room = |coordinate| {
			intent.conversations.as_slice().iter().any(|row| {
				matches!(row, workspace::Conversation::Room(room)
					if room.seat.map(|key| custody::Coordinate::new(custody::Role::RoomSeat, key)) == Some(coordinate)
						|| room.entrance() == Some(coordinate))
			})
		};
		let invitation = |coordinate| {
			intent.invitations.as_slice().iter().any(|invitation| {
				matches!(invitation.authority, workspace::InvitationAuthority::RoomAccess(key)
					if custody::Coordinate::new(custody::Role::RoomAccess, key) == coordinate)
			})
		};
		let directory = |coordinate| {
			intent
				.directories
				.as_slice()
				.iter()
				.any(|row| custody::Coordinate::new(custody::Role::DirectoryAccess, row.access) == coordinate)
		};
		let held = (room(self.room) || invitation(self.room))
			&& self.beside.is_none_or(|beside| room(beside) || directory(beside));
		held.then(|| core::iter::once(self.room).chain(self.beside))
	}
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
/// room's public digest a steward governs. A way in answers the manager's and
/// the seat it offers. What the intent does not select is answered with
/// `Void`, and so is a room that arrives from another server than the one it
/// is read beside.
pub(in crate::session::managed::content) fn invoke(
	host: &glowcap::Host,
	call: &mut Call<'_>,
	input: Invocation<'_>,
) -> Result<Argument> {
	use rooms_application::room::{authority, queries};
	let record = records::decode(input)?;
	let asked = Identified::read(input.args)?;
	if asked.selected(&record.intent).is_none() {
		return Ok(Argument::Void);
	}
	let resolve = |call: &mut Call<'_>, coordinate| {
		let field = record
			.custody
			.get(coordinate)
			.ok_or_else(|| refuse("room identity custody is absent"))?;
		records::reference(&field).resolve(call, input)
	};
	let target = resolve(call, asked.room)?;
	if let Some(beside) = asked.beside {
		let beside = resolve(call, beside)?;
		if !connection::same_exporter(host, call, &target, &beside)? {
			return Ok(Argument::Void);
		}
	}
	let read = |verb| ReadMethod { verb, results: &[] };
	let second = if asked.room.role == custody::Role::RoomSeat {
		authority::ROOM_IDENTITY
	} else {
		queries::OFFERS
	};
	let methods = [read(authority::MANAGED_IDENTITY), read(second)];
	call.disclose_reads_copying(&target, &[ReadInterface { methods: &methods }], 0)
		.map(Argument::Reference)
}
