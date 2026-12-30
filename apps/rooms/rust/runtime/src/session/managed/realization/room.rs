//! A room's worker selects the row it joins and takes the seat it was given.
use super::*;

impl<P: Tasks + Deadline + Clone + 'static> Session<P> {
	pub async fn room_source(&self, row: &workspace::Room, intent: &workspace::Intent) -> Result<Source<P>> {
		if !row.requests_membership() || !row.has_entrance() {
			return Err(Error::stale("room has no held entrance"));
		}
		let nickname = workspace::RoomNickname::select(intent, &row.directory)
			.ok_or_else(|| Error::stale("room has no directory nickname"))?;
		if nickname.text().text().as_str() == Some("") {
			// No room seats a member with no name, so the join waits for the
			// person to choose one instead of being asked and refused.
			return Err(Error::coded(
				rooms_application::failure::FailureCode::NickNeeded,
				"the directory holds no nickname to join its rooms with",
			));
		}
		self.realization_source(Selection::Room {
			id: row.id.clone(),
			directory: row.directory.clone(),
			nickname,
			access: row.access,
			accepted: row.accepted,
			public_entry: row.public_entry.clone(),
			publication: row.publication.clone(),
			seat: row.seat,
			subject: row.subject,
			files: row.files,
			inbox: row.inbox,
			source: row
				.source
				.ok_or_else(|| Error::stale("room has no initiating session source"))?,
		})
		.await
	}
}
impl<P: Deadline + Clone> Source<P> {
	pub(super) fn room_nick(&self) -> Result<&str> {
		let Selection::Room { nickname, .. } = &self.selection else {
			return Err(Error::invalid("room nickname requires a room selection"));
		};
		// snapshot already checked this immutable identity against current intent.
		nickname
			.text()
			.text()
			.as_str()
			.ok_or_else(|| Error::stale("room has no directory nickname"))
	}
	pub async fn acquire_membership(
		&self,
		command: &Operation<P>,
		destination: MembershipDestinations,
	) -> Result<ResultAcquisition<P>> {
		let Selection::Room { id, .. } = &self.selection else {
			return Err(Error::invalid("membership acquisition requires a room worker"));
		};
		let original = self.original_arguments(command, "joinRoom")?;
		let acquired: results::Membership = result(&command.result().await.map_err(Error::from)?)?;
		if acquired.subject.is_some() != destination.subject.is_some()
			|| acquired.files.is_some() != destination.files.is_some()
		{
			return Err(Error::invalid(
				"membership destinations do not match the committed facets",
			));
		}
		let mut snapshot = self.snapshot().await?;
		if original.get(1).map(String::as_str) != Some(self.room_nick()?) {
			return Err(Error::stale("room nickname intent changed during subscription"));
		}
		let row = snapshot
			.intent
			.conversations
			.as_mut_slice()
			.iter_mut()
			.find_map(|row| match row {
				workspace::Conversation::Room(row) if row.id == *id => Some(row),
				_ => None,
			})
			.ok_or_else(|| Error::closed("room was retired"))?;
		let selected = [
			(
				Some(custody::Coordinate::new(custody::Role::RoomSeat, acquired.seat)),
				Some(custody::Coordinate::new(custody::Role::RoomSeat, destination.seat)),
				row.seat
					.map(|key| custody::Coordinate::new(custody::Role::RoomSeat, key)),
			),
			(
				acquired
					.subject
					.map(|key| custody::Coordinate::new(custody::Role::RoomSubject, key)),
				destination
					.subject
					.map(|key| custody::Coordinate::new(custody::Role::RoomSubject, key)),
				row.subject
					.map(|key| custody::Coordinate::new(custody::Role::RoomSubject, key)),
			),
			(
				acquired
					.files
					.map(|key| custody::Coordinate::new(custody::Role::RoomFiles, key)),
				destination
					.files
					.map(|key| custody::Coordinate::new(custody::Role::RoomFiles, key)),
				row.files
					.map(|key| custody::Coordinate::new(custody::Role::RoomFiles, key)),
			),
		];
		let imports: Vec<_> = selected
			.iter()
			.filter_map(|(result, destination, _)| {
				Some(ResultImport {
					result: (*result)?,
					destination: (*destination)?,
				})
			})
			.collect();
		let mut releases: Vec<_> = selected
			.iter()
			.filter_map(|(_, destination, old)| old.filter(|old| Some(*old) != *destination))
			.collect();
		row.seat = Some(destination.seat);
		row.seat_kind = Some(acquired.kind);
		row.subject = destination.subject;
		row.files = destination.files;
		releases.retain(|old| !snapshot.intent.coordinates().any(|field| field == *old));
		command
			.prepare_result_acquisition(snapshot.revision, &imports, &releases, &snapshot.intent)
			.map_err(Error::from)
	}
}
