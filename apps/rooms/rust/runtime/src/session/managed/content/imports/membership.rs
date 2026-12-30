//! A participant may install only the seat and facets its original join
//! returned, in that same room and callback. They take the place of the
//! room's present seat, if it has one.
use super::*;
use rooms_application::content::session::results::Membership;

impl Request<'_> {
	/// Membership results remain tied to both original targets and to the
	/// initiating grant, even if a manager reuses their scalar coordinates.
	pub(super) fn membership_origins<'r>(
		&self,
		record: &'r MetadataRecord,
		receipt: &'r custody::EffectReceipt<records::Metadata>,
	) -> Result<Option<[OriginTargets<'r>; 3]>> {
		// Installing a worker source is a management recovery. It restores
		// the receipt's initiating grant alongside its results, even if the
		// original callback or entrance has since left the workspace.
		// membership_delta excludes this form from participant authority.
		if self
			.replacement
			.as_ref()
			.is_some_and(|replacement| replacement.source.is_some())
		{
			return Ok(None);
		}
		if !self
			.selections
			.iter()
			.any(|entry| entry.result.role == custody::Role::RoomSeat)
		{
			return Ok(None);
		}
		let original = original_text(text(self.intent)?)?;
		let [_, _, verb, id, _, callback] = original.as_slice() else {
			return Ok(None);
		};
		if text(verb)? != "joinRoom" {
			return Ok(None);
		}
		let room = record
			.intent
			.room(text(id)?)
			.ok_or_else(|| refuse("original membership room was removed"))?;
		let callback = serde_json::from_str(text(callback)?).map_err(|_| refuse("invalid original room callback"))?;
		// A write asked again after it landed finds its callback on the seat.
		if room.entering != Some(callback) && room.inbox != Some(callback) {
			return Err(refuse("original membership callback was replaced"));
		}
		let pair = |coordinate: Coordinate| {
			let original = receipt
				.targets
				.as_slice()
				.iter()
				.map(|field| field.borrowed())
				.find(|target| target.coordinate() == coordinate)
				.ok_or_else(|| refuse("original membership target was replaced"))?;
			held_at(record, original, "original membership target is absent")
		};
		let entrance = room
			.entrance()
			.ok_or_else(|| refuse("original membership entrance is absent"))?;
		let source = room
			.source
			.and_then(|key| record.custody.get(Coordinate::new(custody::Role::SessionAccess, key)))
			.ok_or_else(|| refuse("original membership source is absent"))?;
		Ok(Some([
			pair(entrance)?,
			pair(Coordinate::new(custody::Role::RoomInbox, callback))?,
			[Retained::SessionAccess(&receipt.source), source],
		]))
	}

	pub(super) fn membership_delta(
		&self,
		record: &MetadataRecord,
		receipt: &custody::EffectReceipt<records::Metadata>,
		replacement: &Replacement,
		conversation: &str,
		candidate: &mut workspace::Intent,
	) -> Result<bool> {
		let Some(current) = record.intent.room(conversation) else {
			return Ok(false);
		};
		let Some(workspace::Conversation::Room(next)) = candidate
			.conversations
			.as_mut_slice()
			.iter_mut()
			.find(|row| row.id().text().as_str() == Some(conversation))
		else {
			return Ok(false);
		};
		let held = [
			current.seat.map(|key| Coordinate::new(custody::Role::RoomSeat, key)),
			current
				.subject
				.map(|key| Coordinate::new(custody::Role::RoomSubject, key)),
			current.files.map(|key| Coordinate::new(custody::Role::RoomFiles, key)),
			current.inbox.map(|key| Coordinate::new(custody::Role::RoomInbox, key)),
		];
		if current.entering.is_none()
			|| next.seat.is_none()
			|| replacement.source.is_some()
			|| !replacement
				.releases
				.iter()
				.all(|release| held.contains(&Some(*release)))
		{
			return Ok(false);
		}
		let targets = receipt.targets.as_slice();
		let contains = |coord| {
			targets
				.iter()
				.any(|target| Some(target.borrowed().coordinate()) == coord)
		};
		if !contains(current.entrance())
			|| !contains(
				current
					.entering
					.map(|key| Coordinate::new(custody::Role::RoomInbox, key)),
			) {
			return Ok(false);
		}
		let destinations = [
			next.seat
				.take()
				.map(|key| Coordinate::new(custody::Role::RoomSeat, key)),
			next.subject
				.take()
				.map(|key| Coordinate::new(custody::Role::RoomSubject, key)),
			next.files
				.take()
				.map(|key| Coordinate::new(custody::Role::RoomFiles, key)),
		];
		let Outcome::Committed { result, retained } = &receipt.outcome else {
			return Ok(false);
		};
		let original = original_text(text(self.intent)?)?;
		let [_, _, _, _, nick, _] = original.as_slice() else {
			return Ok(false);
		};
		// The room decides what a seat may do and the join named it, so the
		// row may only repeat both.
		let answered: Membership = serde_json::from_str(
			result
				.text()
				.as_str()
				.ok_or_else(|| refuse("invalid membership result"))?,
		)
		.map_err(|_| refuse("invalid membership result"))?;
		if next.seat_kind != Some(answered.kind)
			|| next.identity != Some(answered.identity)
			|| next.watching != text(nick)?.is_empty()
			|| next.reconnect != current.reconnect.granted(next.watching)
			|| next.inbox != current.entering
			|| next.entering.is_some()
		{
			return Ok(false);
		}
		next.seat = current.seat;
		next.seat_kind = current.seat_kind;
		next.watching = current.watching;
		next.reconnect = current.reconnect;
		next.identity.clone_from(&current.identity);
		next.subject = current.subject;
		next.files = current.files;
		next.inbox = current.inbox;
		next.entering = current.entering;
		if destinations.iter().flatten().count() != self.selections.len()
			|| self.selections.len() != retained.as_slice().len()
		{
			return Ok(false);
		}
		Ok(self.selections.iter().all(|entry| {
			destinations.contains(&Some(entry.destination))
				&& entry.destination.role == entry.result.role
				&& record.custody.get(entry.destination).is_none()
				&& retained
					.as_slice()
					.iter()
					.any(|field| field.borrowed().coordinate() == entry.result)
		}) && *candidate == record.intent)
	}
}

#[cfg(test)]
mod tests {
	use super::super::rooms::tests::{at, coordinate, key, receipt, record};
	use super::*;
	use custody::{Held, RetainedField, Role};
	use rooms_application::{
		fields::{List, Text},
		room::policy::MembershipKind,
	};

	/// A participant submits the workspace row itself, so the row's claim about
	/// its seat has to be the room's own answer.
	#[test]
	fn a_joined_row_repeats_the_seat_the_room_gave() {
		let mut record = record();
		let workspace::Conversation::Room(room) = &mut record.intent.conversations.as_mut_slice()[0] else {
			panic!("the fixture holds a room");
		};
		room.seat = None;
		room.entering = Some(key(1));
		let canonical = r#"["join",1,"joinRoom",["room","ada","{}"]]"#;
		let mut receipt = receipt(
			canonical,
			vec![
				RetainedField::RoomAccess(Held {
					key: key(1),
					reference: at(1, 3),
				}),
				RetainedField::RoomInbox(Held {
					key: key(1),
					reference: at(1, 5),
				}),
			],
		);
		let answer = serde_json::json!({
			"kind": "observer", "seat": coordinate(Role::RoomSeat, 1).key, "subject": null, "files": null, "identity": "garden"
		});
		receipt.outcome = Outcome::Committed {
			result: Text::new(answer.to_string().into()).unwrap(),
			retained: List::new(vec![RetainedField::RoomSeat(Held {
				key: key(1),
				reference: at(2, 0),
			})])
			.unwrap(),
		};
		let admitted = |kind: Option<MembershipKind>, watching: bool, identity: &str| {
			let mut candidate = record.intent.clone();
			let workspace::Conversation::Room(room) = &mut candidate.conversations.as_mut_slice()[0] else {
				panic!("the fixture holds a room");
			};
			room.seat = Some(key(9));
			room.seat_kind = kind;
			room.watching = watching;
			room.identity = Some(Text::new(identity.into()).unwrap());
			room.inbox = room.entering.take();
			let request = Request {
				operation: rooms_application::session::state::OperationId::new("join".into()).unwrap(),
				intent: &canonical.into(),
				selections: vec![Selection {
					result: coordinate(Role::RoomSeat, 1),
					destination: coordinate(Role::RoomSeat, 9),
				}],
				replacement: None,
				created: false,
			};
			let replacement = Replacement {
				expected: 1,
				releases: Vec::new(),
				intent: "",
				source: None,
			};
			request
				.membership_delta(&record, &receipt, &replacement, "room", &mut candidate)
				.unwrap()
		};
		assert!(admitted(Some(MembershipKind::Observer), false, "garden"));
		assert!(!admitted(Some(MembershipKind::Participant), false, "garden"));
		assert!(!admitted(None, false, "garden"));
		assert!(
			!admitted(Some(MembershipKind::Observer), true, "garden"),
			"the join named its seat"
		);
		assert!(
			!admitted(Some(MembershipKind::Observer), false, "orchard"),
			"another room answered"
		);
	}
}
