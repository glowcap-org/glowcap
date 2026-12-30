//! Imported room roles are checked against the room the session stands in:
//! the seat it holds there, or the entrance the same acquisition imports.
use super::*;
use rooms_application::room::authority;
use std::{future::poll_fn, task::Poll};

/// Where a room's identity is asked while its roles are imported.
enum Standing<'a> {
	/// This acquisition imports the room's entrance too, so the session holds
	/// no seat and the imported entrance answers.
	Imported(&'a Import),
	/// The session already stands in the room, and the facade over its seat
	/// answers.
	Seated(Ref),
}

/// Something one row answers which room it is by.
enum Known {
	/// The seat held in it, or the link or accepted invitation it is entered by.
	Held(custody::Coordinate),
	/// The listing it was entered by, on this directory.
	Listed(workspace::Id, rooms_application::fields::Text<128, true>),
}
impl Known {
	fn of(room: &workspace::Room) -> Option<Self> {
		if let Some(seat) = room.seat {
			return Some(Self::Held(custody::Coordinate::new(custody::Role::RoomSeat, seat)));
		}
		match room.entrance()? {
			entrance if entrance.role == custody::Role::DirectoryAccess => {
				Some(Self::Listed(room.directory.clone(), room.publication.clone()?))
			}
			entrance => Some(Self::Held(entrance)),
		}
	}
}

impl<D: Deadline + Clone> Workspace<D> {
	/// Each imported entrance names its room. An entrance to a room the
	/// session already holds becomes that room's way in instead of a second
	/// row: the held row takes the import as its access and the staged row
	/// goes. Rooms match by the manager identity the entrance and the held row
	/// both answer, never by name, because two rooms on one directory can
	/// share a name.
	pub async fn resolve_imported_rooms(&self, imports: &mut Vec<Import>, intent: &mut Intent) -> Result<(), Error> {
		let mut at = 0;
		while at < intent.conversations.as_slice().len() {
			let staged = match &intent.conversations.as_slice()[at] {
				workspace::Conversation::Room(room) => room.access.and_then(|access| {
					imports
						.iter()
						.find(|entry| entry.coordinate == custody::Coordinate::new(custody::Role::RoomAccess, access))
						.map(|entry| {
							(
								access,
								entry.reference.clone(),
								room.directory.clone(),
								room.seat.is_none(),
							)
						})
				}),
				_ => None,
			};
			let Some((access, imported, directory, unseated)) = staged else {
				at += 1;
				continue;
			};
			let mut held = if unseated {
				Self::rooms_on(intent, &directory)
			} else {
				Vec::new()
			};
			// A row that arrives with this one is not held yet, so nothing can
			// answer for it.
			held.retain(|(index, known)| {
				*index != at
					&& !matches!(known, Known::Held(coordinate)
						if imports.iter().any(|import| import.coordinate == *coordinate))
			});
			let standing = if held.is_empty() {
				None
			} else {
				let identity = self.entrance_identity(&imported).await?;
				self.standing_in(held, &identity).await
			};
			match standing {
				Some(index) => {
					// The staged row's other fields go with it, so nothing is
					// imported that no row refers to.
					let entrance = custody::Coordinate::new(custody::Role::RoomAccess, access);
					let dropped: Vec<custody::Coordinate> = intent.conversations.as_slice()[at]
						.coordinates()
						.filter(|coordinate| *coordinate != entrance)
						.collect();
					imports.retain(|import| !dropped.contains(&import.coordinate));
					if let workspace::Conversation::Room(room) = &mut intent.conversations.as_mut_slice()[index] {
						room.enter_through(access, true);
					}
					intent.conversations.remove(at);
				}
				None => {
					let reply = self
						.caller
						.call(
							&imported,
							rooms_application::room::queries::CALLED,
							&[],
							"the imported room did not identify its name",
						)
						.await?;
					let name = rooms_application::fields::Text::new(
						reply
							.as_str()
							.ok_or_else(|| loam::refusal("invalid imported room name"))?
							.into(),
					)
					.ok_or_else(|| loam::refusal("invalid imported room name"))?;
					if let workspace::Conversation::Room(room) = &mut intent.conversations.as_mut_slice()[at] {
						room.name = name;
					}
					at += 1;
				}
			}
		}
		Ok(())
	}
	/// Take the invitation `id` up, and answer the change to submit with the
	/// conversation it opens. An invitation to a room the session already holds
	/// becomes that room's way in, by the rule `resolve_imported_rooms` keeps
	/// for a link, so nobody holds one room twice.
	pub async fn prepare_invited_room(&self, id: &str) -> Result<(Acquisition<D>, workspace::Id), Error> {
		let snapshot = self.snapshot().await?;
		let mut intent = snapshot.intent;
		let at = intent
			.invitations
			.as_slice()
			.iter()
			.position(|row| row.id.text().as_str() == Some(id))
			.ok_or_else(|| loam::refusal("the invitation is no longer held"))?;
		let invitation = intent.invitations.as_slice()[at].clone();
		let workspace::InvitationAuthority::RoomAccess(access) = invitation.authority else {
			return Err(loam::refusal("the invitation holds no way into a room").into());
		};
		let held = Self::rooms_on(&intent, &invitation.directory);
		let standing = if held.is_empty() {
			None
		} else {
			let entrance = custody::Coordinate::new(custody::Role::RoomAccess, access);
			let identity = self
				.management_identity_through(&self.held_reader(entrance).await?)
				.await?;
			self.standing_in(held, &identity).await
		};
		intent.invitations.remove(at);
		let room = match standing.map(|index| &mut intent.conversations.as_mut_slice()[index]) {
			Some(workspace::Conversation::Room(room)) => {
				room.enter_through(access, false);
				room.id.clone()
			}
			_ => {
				let name = rooms_application::fields::Text::new(invitation.label.text().clone())
					.ok_or_else(|| loam::refusal("invalid invited room name"))?;
				let room = workspace::Room::invited(
					invitation.id.clone(),
					invitation.directory,
					name,
					access,
					invitation.source,
				);
				intent
					.conversations
					.try_push(workspace::Conversation::Room(Box::new(room)))
					.map_err(|_| loam::refusal("workspace conversations are full"))?;
				invitation.id
			}
		};
		let change = self.prepare_acquisition(snapshot.revision, Vec::new(), &[], &intent)?;
		Ok((change, room))
	}
	/// The rooms of `intent` on `directory`, by what each can be known by.
	fn rooms_on(intent: &Intent, directory: &workspace::Id) -> Vec<(usize, Known)> {
		let rows = intent.conversations.as_slice().iter().enumerate();
		rows.filter_map(|(index, row)| match row {
			workspace::Conversation::Room(room) if room.directory == *directory => Some((index, Known::of(room)?)),
			_ => None,
		})
		.collect()
	}
	/// The conversation already standing in the room `publication` lists, or
	/// none. A directory can list a room another one holds, and that room seats
	/// one membership per connection, so a second one would end the first. The
	/// entrance and the held seats answer the same manager identity.
	pub async fn standing_in_listed(&self, directory: &str, publication: &str) -> Result<Option<workspace::Id>, Error> {
		let intent = self.snapshot().await?.intent;
		let seated: Vec<_> = intent
			.conversations
			.as_slice()
			.iter()
			.enumerate()
			.filter_map(|(index, row)| match row {
				workspace::Conversation::Room(room) => room.seat.map(|seat| {
					let seat = custody::Coordinate::new(custody::Role::RoomSeat, seat);
					(index, Known::Held(seat))
				}),
				_ => None,
			})
			.collect();
		if seated.is_empty() {
			return Ok(None);
		}
		let identity = match self
			.directory_reader(directory)
			.await?
			.publication_identity(publication)
			.await
		{
			Ok(identity) => identity,
			// No answer came, so entering could end a seat held in that room.
			Err(error) if error.connection_failed() || matches!(error, Error::RequestTimedOut(_)) => return Err(error),
			// tolerant: a listed room that cannot name itself is entered as
			// its own conversation.
			Err(_) => return Ok(None),
		};
		let standing = self.standing_in(seated, &identity).await;
		Ok(standing.map(|index| intent.conversations.as_slice()[index].id().clone()))
	}
	/// The held row that answers the manager identity `identity`, if the
	/// session holds that room. Every row is asked at once.
	async fn standing_in(&self, held: Vec<(usize, Known)>, identity: &str) -> Option<usize> {
		let mut asked: Vec<_> = held
			.into_iter()
			.map(|(index, known)| {
				Box::pin(async move {
					// tolerant: a row that does not answer is not the room asked
					// about, and the staged row keeps its own place.
					let answered = self.identity_of(&known).await.ok();
					(answered.as_deref() == Some(identity)).then_some(index)
				})
			})
			.collect();
		poll_fn(|cx| {
			let mut standing = None;
			asked.retain_mut(|asked| match asked.as_mut().poll(cx) {
				Poll::Ready(found) => {
					standing = standing.or(found);
					false
				}
				Poll::Pending => true,
			});
			if standing.is_some() || asked.is_empty() {
				Poll::Ready(standing)
			} else {
				Poll::Pending
			}
		})
		.await
	}
	async fn identity_of(&self, known: &Known) -> Result<String, Error> {
		match known {
			Known::Held(coordinate) => {
				self.management_identity_through(&self.held_reader(*coordinate).await?)
					.await
			}
			Known::Listed(directory, publication) => {
				let (directory, publication) = (directory.text().as_str(), publication.text().as_str());
				let (Some(directory), Some(publication)) = (directory, publication) else {
					return Err(loam::refusal("the listing is not text").into());
				};
				self.directory_reader(directory)
					.await?
					.publication_identity(publication)
					.await
			}
		}
	}
	async fn entrance_identity(&self, entrance: &Ref) -> Result<String, Error> {
		let reply = self
			.caller
			.call(
				entrance,
				authority::MANAGED_IDENTITY,
				&[],
				"the imported room did not identify its manager",
			)
			.await?;
		Ok(authority::management_identity(&crate::Value(&reply))?.to_owned())
	}
	/// The identity facade over the exact seat or way in `held` names, or none
	/// when the session answers that no room or invitation of its selects it.
	/// A seat answers the manager's identity and the room's public digest, and
	/// a way in the manager's alone.
	async fn room_identity_reader(&self, held: custody::Coordinate) -> Result<Option<Ref>, Error> {
		let selected = serde_json::to_string(&held).map_err(|_| loam::refusal("invalid room coordinate"))?;
		let reply = self.call("room-identity-reader", &[selected.into()]).await?;
		if matches!(reply, Argument::Void) {
			return Ok(None);
		}
		Self::capability(&reply).map(Some)
	}
	/// The facade over a seat or a way in, refusing when the session holds no
	/// such one.
	async fn held_reader(&self, held: custody::Coordinate) -> Result<Ref, Error> {
		self.room_identity_reader(held)
			.await?
			.ok_or_else(|| loam::refusal("the session does not hold that room").into())
	}
	async fn room_identity_through(&self, reader: &Ref) -> Result<String, Error> {
		let reply = self
			.caller
			.call(
				reader,
				authority::ROOM_IDENTITY,
				&[],
				"the exact room did not identify its link",
			)
			.await?;
		Ok(authority::seat_room_identity(&crate::Value(&reply))?.into())
	}
	async fn management_identity_through(&self, reader: &Ref) -> Result<String, Error> {
		let reply = self
			.caller
			.call(
				reader,
				authority::MANAGED_IDENTITY,
				&[],
				"the exact room did not identify its manager",
			)
			.await?;
		Ok(authority::management_identity(&crate::Value(&reply))?.into())
	}
	pub async fn room_identity(&self, seat: custody::Coordinate) -> Result<String, Error> {
		self.room_identity_through(&self.held_reader(seat).await?).await
	}
	pub async fn room_management_identity(&self, seat: custody::Coordinate) -> Result<String, Error> {
		self.management_identity_through(&self.held_reader(seat).await?).await
	}
	/// Whether `link` arrives over the session `entrance` arrives over, or both
	/// are local to this Host.
	fn same_server(&self, entrance: &Ref, link: &Ref) -> Result<bool, Error> {
		let host = self.caller.host();
		Ok(
			match (host.reference_session(entrance)?, host.reference_session(link)?) {
				(Some(entrance), Some(link)) => entrance.same_session(&link),
				(None, None) => true,
				_ => false,
			},
		)
	}
	/// Both product fronts perform the same identity checks before preparing the
	/// retained acquisition. The transaction subsequently verifies each actual
	/// capability/recipe pair and the original workspace revision. A seat the
	/// session's current intent does not select means the candidate that names
	/// it is stale, which reads as a workspace conflict.
	pub async fn validate_room_authority_imports(&self, imports: &[Import], intent: &Intent) -> Result<(), Error> {
		for conversation in intent.conversations.as_slice() {
			let workspace::Conversation::Room(room) = conversation else {
				continue;
			};
			let manager = room.control.and_then(|key| {
				imports
					.iter()
					.find(|entry| entry.coordinate == custody::Coordinate::new(custody::Role::RoomControl, key))
			});
			let moderator = room.moderator.and_then(|key| {
				imports
					.iter()
					.find(|entry| entry.coordinate == custody::Coordinate::new(custody::Role::RoomAccess, key))
			});
			if manager.is_none() && moderator.is_none() {
				continue;
			}
			let imported = room.access.and_then(|access| {
				imports
					.iter()
					.find(|entry| entry.coordinate == custody::Coordinate::new(custody::Role::RoomAccess, access))
			});
			let standing = match (imported, room.seat) {
				(Some(entry), _) => Standing::Imported(entry),
				(None, Some(seat)) => {
					let seat = custody::Coordinate::new(custody::Role::RoomSeat, seat);
					Standing::Seated(self.room_identity_reader(seat).await?.ok_or(Error::WorkspaceConflict)?)
				}
				(None, None) => {
					return Err(loam::refusal("join the room before taking a link to manage or moderate it").into());
				}
			};
			// A room's identity is readable by any member, so a link elsewhere
			// could answer it. An entrance imported alongside names the server
			// the link must reach. A seat is held inside the managed runtime and
			// this client reads it only through a facade, so a seated room is
			// proved by identity alone.
			if let Standing::Imported(entry) = &standing {
				for link in [manager, moderator].into_iter().flatten() {
					if !self.same_server(&entry.reference, &link.reference)? {
						return Err(loam::refusal("that link does not reach this room's server").into());
					}
				}
			}
			if let Some(manager) = manager {
				let governed = self
					.caller
					.call(
						&manager.reference,
						authority::GOVERNS,
						&[],
						"the manager did not identify its room",
					)
					.await?;
				let identity = match &standing {
					Standing::Imported(entry) => {
						self.caller
							.call(
								&entry.reference,
								authority::MANAGED_IDENTITY,
								&[],
								"the imported room did not identify its manager",
							)
							.await?
					}
					Standing::Seated(reader) => self.management_identity_through(reader).await?.into(),
				};
				authority::verify_manager(&crate::Value(&governed), &crate::Value(&identity))?;
			}
			if let Some(moderator) = moderator {
				let identity = match &standing {
					Standing::Imported(entry) => {
						let uri = entry.uri.as_ref().ok_or_else(|| {
							loam::refusal("moderator import requires the exact room publication recipe")
						})?;
						let sturdy = glowcap::parse_sturdyref(uri, glowcap::CaptpVersion::V1_0)?;
						let token = core::str::from_utf8(&sturdy.swissnum)
							.map_err(|_| loam::refusal("the room link is not well formed"))?;
						authority::room_identity(token)?
					}
					Standing::Seated(reader) => self.room_identity_through(reader).await?,
				};
				let governed = self
					.caller
					.call(
						&moderator.reference,
						authority::GOVERNS,
						&[],
						"the moderator did not identify its room",
					)
					.await?;
				authority::verify_steward(&crate::Value(&governed), &identity)?;
			}
		}
		Ok(())
	}
}
