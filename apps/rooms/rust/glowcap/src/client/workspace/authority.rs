//! Imported room roles are checked against the room the session stands in:
//! the seat it holds there, or the entrance the same acquisition imports.
use super::*;
use rooms_application::room::{authority, membership::Identity, policy::MembershipKind};

/// Where a room's identity is asked while its roles are imported.
enum Standing<'a> {
	/// This acquisition imports the room's entrance too, so the session holds
	/// no seat and the imported entrance answers.
	Imported(&'a Import),
	/// The session already stands in the room, and the facade over its seat
	/// answers.
	Seated(Ref),
}

/// The rooms `intent` holds, each with the place of its row.
fn rooms(intent: &Intent) -> impl Iterator<Item = (usize, &workspace::Room)> {
	let rows = intent.conversations.as_slice().iter().enumerate();
	rows.filter_map(|(index, row)| match row {
		workspace::Conversation::Room(room) => Some((index, &**room)),
		workspace::Conversation::Direct(_) => None,
	})
}
fn directory_access(intent: &Intent, id: &workspace::Id) -> Option<custody::FieldKey<custody::DirectoryAccess>> {
	intent
		.directories
		.as_slice()
		.iter()
		.find(|row| row.id == *id)
		.map(|row| row.access)
}

impl<D: Deadline + Clone> Workspace<D> {
	/// Each imported entrance names its room. An entrance to a room the
	/// session already holds becomes that room's way in instead of a second
	/// row: the held row takes the import as its access and the staged row
	/// goes. Rooms match by the identity each answers, never by name, because
	/// two rooms on one directory can share a name.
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
			// A link's directory is the server its own address names, so the row
			// it can stand for is on that directory.
			let beside = |index: usize, room: &workspace::Room| index != at && room.directory == directory;
			if unseated {
				self.identify(intent, beside).await;
			}
			let known = |(index, room): &(usize, &workspace::Room)| beside(*index, room) && room.identity.is_some();
			let identity = if unseated && rooms(intent).any(|row| known(&row)) {
				Some(self.identity_through(&imported).await?)
			} else {
				None
			};
			let standing = rooms(intent)
				.find(|row| known(row) && row.1.identity == identity)
				.map(|(index, room)| (index, room.clone()));
			match standing {
				Some((index, held)) => {
					let way = workspace::WayIn {
						access,
						offers: self.offered_through(&imported).await?,
						link: true,
					};
					let held = self.still_offered(&held).await;
					// The staged row's other fields go with it, so nothing is
					// imported that no row refers to.
					let entrance = custody::Coordinate::new(custody::Role::RoomAccess, access);
					let dropped: Vec<custody::Coordinate> = intent.conversations.as_slice()[at]
						.coordinates()
						.filter(|coordinate| *coordinate != entrance)
						.collect();
					imports.retain(|import| !dropped.contains(&import.coordinate));
					if let workspace::Conversation::Room(room) = &mut intent.conversations.as_mut_slice()[index] {
						room.enter_through(way, held);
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
						room.identity = identity;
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
		let entrance = custody::Coordinate::new(custody::Role::RoomAccess, access);
		let reader = self.held_reader(entrance).await?;
		let identity = self.identity_through(&reader).await?;
		self.identify(&mut intent, |_, _| true).await;
		// A capability handed over live has no link to come back by.
		// tolerant: a session that may not read its own links takes this one as
		// a way in for the present connection, which never costs it a link.
		let link = self.custody_recipe(entrance).await.ok().flatten();
		let mut standing = None;
		for (index, room) in rooms(&intent).filter(|(_, room)| room.identity.as_ref() == Some(&identity)) {
			// Any server can claim another's identity, so the invitation has to
			// arrive from the server the held room is on.
			let beside = match room.seat {
				Some(seat) => custody::Coordinate::new(custody::Role::RoomSeat, seat),
				None => match directory_access(&intent, &room.directory) {
					Some(access) => custody::Coordinate::new(custody::Role::DirectoryAccess, access),
					None => continue,
				},
			};
			if self.room_identity_reader(entrance, Some(beside)).await?.is_some() {
				// The link the row already goes in by is no other way in, and
				// taking it again would end the seat it gave.
				let way = if link.is_some() && self.held_link(room).await == link {
					None
				} else {
					let way = workspace::WayIn {
						access,
						offers: self.offered_through(&reader).await?,
						link: link.is_some(),
					};
					Some((way, self.still_offered(room).await))
				};
				standing = Some((index, way));
				break;
			}
		}
		intent.invitations.remove(at);
		let standing = standing.and_then(|(index, way)| match &mut intent.conversations.as_mut_slice()[index] {
			workspace::Conversation::Room(room) => {
				match way {
					Some((way, held)) => room.enter_through(way, held),
					None => room.ask_in(),
				}
				Some(room.id.clone())
			}
			workspace::Conversation::Direct(_) => None,
		});
		let room = match standing {
			Some(room) => room,
			None => {
				let name = rooms_application::fields::Text::new(invitation.label.text().clone())
					.ok_or_else(|| loam::refusal("invalid invited room name"))?;
				let mut room = workspace::Room::invited(
					invitation.id.clone(),
					invitation.directory,
					name,
					access,
					invitation.source,
				);
				room.identity = Some(identity);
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
	/// The conversation this session already holds for the room `publication`
	/// lists, or none. A directory can list a room another one holds, and that
	/// room seats one membership per connection, so a second one would end the
	/// first. A listing that claims another room's identity only opens that
	/// room's own row, which is entered through its own way in.
	pub async fn standing_in_listed(&self, directory: &str, publication: &str) -> Result<Option<workspace::Id>, Error> {
		let mut intent = self.snapshot().await?.intent;
		self.identify(&mut intent, |_, _| true).await;
		if !rooms(&intent).any(|(_, room)| room.identity.is_some()) {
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
		Ok(rooms(&intent)
			.find(|(_, room)| room.identity.as_ref() == Some(&identity))
			.map(|(_, room)| room.id.clone()))
	}
	/// Record which room each row `among` picks is, where the row does not say
	/// yet. A row learns it with its first seat, so one whose join has not
	/// landed asks its own way in. They are asked together, so the wait is one
	/// server's and not the sum of every one that does not answer.
	async fn identify(&self, intent: &mut Intent, among: impl Fn(usize, &workspace::Room) -> bool) {
		let rows = intent.conversations.as_mut_slice().iter_mut().enumerate();
		let unnamed = rows.filter_map(|(index, row)| match row {
			workspace::Conversation::Room(room) if room.identity.is_none() && among(index, room) => Some(room),
			_ => None,
		});
		futures_util::future::join_all(unnamed.map(|room| async move {
			if let Some(way) = self.own_way_in(room).await {
				// tolerant: a way in that does not say which room it opens
				// cannot match another one, so its row stays its own.
				room.identity = self.identity_through(&way).await.ok();
			}
		}))
		.await;
	}
	/// The link the row goes in by, or none when it goes in another way.
	async fn held_link(&self, room: &workspace::Room) -> Option<String> {
		let access = custody::Coordinate::new(custody::Role::RoomAccess, room.access?);
		// tolerant: a link the session cannot read compares as another one, and
		// the row then takes the better of the two.
		self.custody_recipe(access).await.ok().flatten()
	}
	/// What the row's own way in still offers. The seat it gave says so while
	/// one is held, and otherwise the way in is asked.
	async fn still_offered(&self, room: &workspace::Room) -> Option<MembershipKind> {
		if room.seat.is_some() {
			return room.seat_kind;
		}
		// tolerant: a way in that does not answer no longer opens, so the other
		// one takes its place.
		self.offered_through(&self.own_way_in(room).await?).await.ok()
	}
	/// A reader over the way in the row holds, or none when it no longer opens.
	async fn own_way_in(&self, room: &workspace::Room) -> Option<Ref> {
		let entrance = room.entrance()?;
		// tolerant: a way in the session cannot reach reads as one that does
		// not open, which is all either caller asks.
		if entrance.role == custody::Role::DirectoryAccess {
			let directory = self.directory_reader(room.directory.text().as_str()?).await.ok()?;
			let publication = room.publication.as_ref()?.text().as_str()?;
			return directory.publication_entrance(publication).await.ok();
		}
		self.held_reader(entrance).await.ok()
	}
	/// The seat a way into a room offers whoever takes it.
	async fn offered_through(&self, entrance: &Ref) -> Result<MembershipKind, Error> {
		super::discovery::offered(&self.caller, entrance).await
	}
	/// The identity facade over the exact seat or way in `held` names, or none
	/// when the session answers that no room or invitation of its selects it, or
	/// that it does not arrive from the server `beside` does.
	/// A seat answers the manager's identity and the room's public digest, and
	/// a way in the manager's and the seat it offers.
	async fn room_identity_reader(
		&self,
		held: custody::Coordinate,
		beside: Option<custody::Coordinate>,
	) -> Result<Option<Ref>, Error> {
		let args = core::iter::once(held)
			.chain(beside)
			.map(super::acquisition::coordinate)
			.collect::<Result<Vec<_>, _>>()?;
		let reply = self.call("room-identity-reader", &args).await?;
		if matches!(reply, Argument::Void) {
			return Ok(None);
		}
		Self::capability(&reply).map(Some)
	}
	/// The facade over a seat or a way in, refusing when the session holds no
	/// such one.
	async fn held_reader(&self, held: custody::Coordinate) -> Result<Ref, Error> {
		self.room_identity_reader(held, None)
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
	/// Which room a seat or a way in belongs to.
	async fn identity_through(&self, reader: &Ref) -> Result<Identity, Error> {
		super::discovery::identified(&self.caller, reader).await
	}
	pub async fn room_identity(&self, seat: custody::Coordinate) -> Result<String, Error> {
		self.room_identity_through(&self.held_reader(seat).await?).await
	}
	pub async fn room_management_identity(&self, seat: custody::Coordinate) -> Result<String, Error> {
		let identity = self.identity_through(&self.held_reader(seat).await?).await?;
		identity
			.text()
			.as_str()
			.map(str::to_owned)
			.ok_or_else(|| authority::Refusal::Identity.into())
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
					Standing::Seated(
						self.room_identity_reader(seat, None)
							.await?
							.ok_or(Error::WorkspaceConflict)?,
					)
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
					Standing::Seated(reader) => {
						self.caller
							.call(
								reader,
								authority::MANAGED_IDENTITY,
								&[],
								"the exact room did not identify its manager",
							)
							.await?
					}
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
