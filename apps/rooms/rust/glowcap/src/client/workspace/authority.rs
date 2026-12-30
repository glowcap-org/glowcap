//! Imported room roles are checked against the room the session stands in:
//! the seat it holds there, or the entrance the same acquisition imports.
use super::*;
use rooms_application::room::{authority, membership::Identity, policy::MembershipKind};

/// Where a room's identity is asked while its roles are imported.
enum Standing<'a> {
	/// This acquisition imports the room's entrance too, so the session holds
	/// no seat and the imported entrance answers.
	Imported(&'a Import),
	/// The session already stands in the room. The seat says which server the
	/// room is on, and the facade over it answers.
	Seated { seat: custody::Coordinate, reader: Ref },
}

/// A way into a room that arrives beside the rows already held.
struct Arriving {
	access: custody::FieldKey<custody::RoomAccess>,
	/// What answers for the room it opens.
	entrance: Ref,
	/// The link it can be opened by again, or none for a room handed over live.
	link: Option<String>,
}
/// How a room already held takes a way in that arrives for it.
enum Way {
	/// It is the one the row goes in by.
	Held,
	/// It is another one, beside what the row's own still offers.
	Another(workspace::WayIn, Option<MembershipKind>),
}
impl Way {
	fn taken_by(self, room: &mut workspace::Room) {
		match self {
			Self::Held => room.ask_in(),
			Self::Another(way, held) => room.enter_through(way, held),
		}
	}
}

/// The rooms `intent` holds, each with the place of its row.
fn rooms(intent: &Intent) -> impl Iterator<Item = (usize, &workspace::Room)> {
	let rows = intent.conversations.as_slice().iter().enumerate();
	rows.filter_map(|(index, row)| match row {
		workspace::Conversation::Room(room) => Some((index, &**room)),
		workspace::Conversation::Direct(_) => None,
	})
}

impl<D: Deadline + Clone> Workspace<D> {
	/// Each imported entrance names its room. An entrance to a room the
	/// session already holds becomes that room's way in instead of a second
	/// row, by the rule `standing_beside` keeps: the staged row goes, and so
	/// does what it alone imported.
	pub async fn resolve_imported_rooms(&self, imports: &mut Vec<Import>, intent: &mut Intent) -> Result<(), Error> {
		let mut at = 0;
		while at < intent.conversations.as_slice().len() {
			let staged = match &intent.conversations.as_slice()[at] {
				workspace::Conversation::Room(room) => room.access.and_then(|access| {
					let entrance = custody::Coordinate::new(custody::Role::RoomAccess, access);
					let import = imports.iter().find(|entry| entry.coordinate == entrance)?;
					let arriving = Arriving {
						access,
						entrance: import.reference.clone(),
						link: import.uri.clone(),
					};
					Some((arriving, room.seat.is_none()))
				}),
				_ => None,
			};
			let Some((arriving, unseated)) = staged else {
				at += 1;
				continue;
			};
			if unseated {
				self.identify(intent, |index| index != at).await;
			}
			let identity = if unseated && rooms(intent).any(|(index, room)| index != at && room.identity.is_some()) {
				Some(self.identity_through(&arriving.entrance).await?)
			} else {
				None
			};
			let standing = match &identity {
				Some(identity) => self.standing_beside(intent, Some(at), identity, &arriving).await?,
				None => None,
			};
			match standing {
				Some((index, way)) => {
					if let workspace::Conversation::Room(room) = &mut intent.conversations.as_mut_slice()[index] {
						way.taken_by(room);
					}
					// Of what the staged row imported, only a link the held row
					// took is still referred to.
					let taken = match &intent.conversations.as_slice()[index] {
						workspace::Conversation::Room(room) => room.access == Some(arriving.access),
						workspace::Conversation::Direct(_) => false,
					};
					let entrance = custody::Coordinate::new(custody::Role::RoomAccess, arriving.access);
					let staged = intent.conversations.remove(at);
					let dropped: Vec<custody::Coordinate> = staged
						.coordinates()
						.filter(|coordinate| !(taken && *coordinate == entrance))
						.collect();
					imports.retain(|import| !dropped.contains(&import.coordinate));
				}
				None => {
					let reply = self
						.caller
						.call(
							&arriving.entrance,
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
	/// becomes that room's way in, by the rule `standing_beside` keeps.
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
		let arriving = Arriving {
			access,
			entrance: self.held_reader(entrance).await?,
			link: self.link(entrance).await,
		};
		let identity = self.identity_through(&arriving.entrance).await?;
		self.identify(&mut intent, |_| true).await;
		let standing = self.standing_beside(&intent, None, &identity, &arriving).await?;
		intent.invitations.remove(at);
		let standing = standing.and_then(|(index, way)| match &mut intent.conversations.as_mut_slice()[index] {
			workspace::Conversation::Room(room) => {
				way.taken_by(room);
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
	/// The row, other than the one at `staged`, already held for the room
	/// `arriving` opens, and how that room takes it. Rooms match by identity
	/// and never by name or directory: two rooms can share a name, and one
	/// server's room can be held through another's listing. Any server can claim
	/// another's identity, so both have to be on one server.
	async fn standing_beside(
		&self,
		intent: &Intent,
		staged: Option<usize>,
		identity: &Identity,
		arriving: &Arriving,
	) -> Result<Option<(usize, Way)>, Error> {
		for (index, room) in rooms(intent) {
			if Some(index) == staged || room.identity.as_ref() != Some(identity) {
				continue;
			}
			let held = self.held_link(room).await;
			// The link the row already goes in by is no other way in, and
			// taking it again would end the seat it gave.
			if held.is_some() && held == arriving.link {
				return Ok(Some((index, Way::Held)));
			}
			let linked = match (&held, &arriving.link) {
				(Some(held), Some(link)) => crate::routes::same_server(held, link).map_err(Error::Binding)?,
				_ => false,
			};
			if !linked && !self.one_server(room, &arriving.entrance).await? {
				continue;
			}
			let way = workspace::WayIn {
				access: arriving.access,
				offers: self.offered_through(&arriving.entrance).await?,
				link: arriving.link.is_some(),
			};
			return Ok(Some((index, Way::Another(way, self.still_offered(room).await))));
		}
		Ok(None)
	}
	/// Whether `entrance` reaches the server `room` is on. A seat ends with its
	/// connection, and a row can go in by a way that no longer opens, so either
	/// one proves it alone. A row that has neither open proves nothing.
	async fn one_server(&self, room: &workspace::Room, entrance: &Ref) -> Result<bool, Error> {
		if let Some(seat) = room.seat {
			let seat = super::acquisition::coordinate(custody::Coordinate::new(custody::Role::RoomSeat, seat))?;
			if self.arrives_beside(seat, entrance).await? {
				return Ok(true);
			}
		}
		let own = match room.entrance() {
			// The directory's connection says who lists the room and not who
			// holds it, so the listed way in is compared.
			Some(way) if way.role == custody::Role::DirectoryAccess => match self.own_way_in(room).await {
				Some(listed) => Argument::Reference(listed),
				None => return Ok(false),
			},
			Some(way) => super::acquisition::coordinate(way)?,
			None => return Ok(false),
		};
		self.arrives_beside(own, entrance).await
	}
	/// The conversation this session already holds for the room `publication`
	/// lists, or none. A directory can list a room another one holds, and that
	/// room seats one membership per connection, so a second one would end the
	/// first. Any server can claim a room's identity, so a held row counts only
	/// when it is on the server the listing leads to.
	pub async fn standing_in_listed(&self, directory: &str, publication: &str) -> Result<Option<workspace::Id>, Error> {
		let mut intent = self.snapshot().await?.intent;
		self.identify(&mut intent, |_| true).await;
		if !rooms(&intent).any(|(_, room)| room.identity.is_some()) {
			return Ok(None);
		}
		let directory = self.directory_reader(directory).await?;
		let listed = async {
			let entrance = directory.publication_entrance(publication).await?;
			let identity = self.identity_through(&entrance).await?;
			Ok::<_, Error>((entrance, identity))
		};
		let (entrance, identity) = match listed.await {
			Ok(listed) => listed,
			// No answer came, so entering could end a seat held in that room.
			Err(error) if error.connection_failed() || matches!(error, Error::RequestTimedOut(_)) => return Err(error),
			// tolerant: a listed room that cannot name itself is entered as
			// its own conversation.
			Err(_) => return Ok(None),
		};
		for (_, room) in rooms(&intent) {
			if room.identity.as_ref() == Some(&identity) && self.one_server(room, &entrance).await? {
				return Ok(Some(room.id.clone()));
			}
		}
		Ok(None)
	}
	/// Record which room each row `among` picks is, where the row does not say
	/// yet. A row learns it with its first seat, so one whose join has not
	/// landed asks its own way in. They are asked together, so the wait is one
	/// server's and not the sum of every one that does not answer.
	async fn identify(&self, intent: &mut Intent, among: impl Fn(usize) -> bool) {
		let rows = intent.conversations.as_mut_slice().iter_mut().enumerate();
		let unnamed = rows.filter_map(|(index, row)| match row {
			workspace::Conversation::Room(room) if room.identity.is_none() && among(index) => Some(room),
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
		self.link(custody::Coordinate::new(custody::Role::RoomAccess, room.access?))
			.await
	}
	/// The link `entrance` is held by, or none for a capability handed over
	/// live, which has no link to come back by.
	async fn link(&self, entrance: custody::Coordinate) -> Option<String> {
		// tolerant: a session that may not read its own links takes each as a
		// way in for the present connection, which never costs it a link.
		self.custody_recipe(entrance).await.ok().flatten()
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
	/// Whether `entrance` comes from the server `held` does: a seat or way in the
	/// session names, or the way in a listing gave. The session holds the
	/// connections, so the session answers.
	async fn arrives_beside(&self, held: Argument, entrance: &Ref) -> Result<bool, Error> {
		let args = [held, Argument::Reference(entrance.clone())];
		match self.call("room-arrives-beside", &args).await {
			Ok(Argument::Boolean(same)) => Ok(same),
			Ok(_) => Err(loam::refusal("invalid room server comparison").into()),
			Err(error) if error.connection_failed() || matches!(error, Error::RequestTimedOut(_)) => Err(error),
			// tolerant: a way in that no longer opens reaches no server, so the
			// room that arrives stays its own row.
			Err(_) => Ok(false),
		}
	}
	/// The identity facade over the exact seat or way in `held` names, or none
	/// when the session answers that no room or invitation of its selects it.
	/// A seat answers the manager's identity and the room's public digest, and
	/// a way in the manager's and the seat it offers.
	async fn room_identity_reader(&self, held: custody::Coordinate) -> Result<Option<Ref>, Error> {
		let reply = self
			.call("room-identity-reader", &[super::acquisition::coordinate(held)?])
			.await?;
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
					let reader = self.room_identity_reader(seat).await?.ok_or(Error::WorkspaceConflict)?;
					Standing::Seated { seat, reader }
				}
				(None, None) => {
					return Err(loam::refusal("join the room before taking a link to manage or moderate it").into());
				}
			};
			// Any member can read a room's identity, so an object on another
			// server could answer it. The link has to reach the server the
			// room is on before its answer counts.
			for link in [manager, moderator].into_iter().flatten() {
				let reaches = match &standing {
					Standing::Imported(entry) => self.same_server(&entry.reference, &link.reference)?,
					Standing::Seated { seat, .. } => {
						self.arrives_beside(super::acquisition::coordinate(*seat)?, &link.reference)
							.await?
					}
				};
				if !reaches {
					return Err(loam::refusal("that link does not reach this room's server").into());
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
					Standing::Seated { reader, .. } => {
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
					Standing::Seated { reader, .. } => self.room_identity_through(reader).await?,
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
