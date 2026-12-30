//! Select a listing in the requesting conversation's existing directory.
//! A repeated request adopts the same conversation even after a lost reply.
use super::*;
use rooms_application::content::session::workspace;
use rooms_glowcap::client::workspace::PublicRoomImport;

impl<D: Deadline + Tasks + Clone + 'static> View<D> {
	/// Read the current room through its exact seated membership. A direct
	/// conversation has no room seat, even when its peer shares a room with us.
	pub async fn room_members(
		&self,
		conversation: &str,
	) -> Result<Vec<rooms_application::room::profile::Entry<String>>, Error> {
		self.settled(self.workspace.room_members(conversation).await)
			.await?
			.ok_or_else(|| Error::Input("members requires a turn in a room with a live seat".into()))
	}

	pub async fn join_listed(&self, conversation: &str, name: &str) -> Result<String, Error> {
		let snapshot = self.snapshot().await?;
		let directory_id = snapshot
			.intent
			.conversations
			.as_slice()
			.iter()
			.find(|row| row.id().text().as_str() == Some(conversation))
			.ok_or_else(|| Error::Input("this turn's conversation no longer exists".into()))?
			.directory();
		let directory = snapshot
			.intent
			.directories
			.as_slice()
			.iter()
			.find(|row| &row.id == directory_id)
			.ok_or_else(|| Error::Input("this turn's directory is no longer held".into()))?;
		let reader = self
			.settled(self.workspace.directory_reader(&keep::text(directory_id)?).await)
			.await?;
		let listings = self.settled(reader.named_rooms(name).await).await?;
		let [listing] = listings.as_slice() else {
			return Err(Error::Input(
				if listings.is_empty() {
					"no listed room has that name in this conversation's directory"
				} else {
					"several publications have that name in this conversation's directory"
				}
				.into(),
			));
		};
		if listing.offers.as_ref().is_none() {
			return Err(Error::Input(
				"this listing offers no public membership; a room invitation is required".into(),
			));
		}
		let same_listing = |row: &workspace::Room| {
			row.directory == directory.id
				&& row.publication.as_ref() == Some(&listing.id)
				&& row
					.public_entry
					.as_ref()
					.is_some_and(|entry| entry.access == directory.access)
		};
		// The room may be one this session already holds through a link or an
		// invitation, which has its name, or through another directory's listing.
		let same_name =
			|room: &workspace::Room| room.directory == directory.id && room.name == listing.name && !same_listing(room);
		let elsewhere = |room: &workspace::Room| room.publication.is_some() && room.directory != directory.id;
		let holds = |held: &dyn Fn(&workspace::Room) -> bool| {
			let mut rows = snapshot.intent.conversations.as_slice().iter();
			rows.any(|row| matches!(row, workspace::Conversation::Room(room) if held(room)))
		};
		let standing = if (listing.kind == rooms_application::directory::PublicationKind::Foreign
			|| holds(&same_name)
			|| holds(&elsewhere))
			&& let Some(publication) = listing.id.text().as_str()
		{
			self.settled(
				self.workspace
					.standing_in_listed(&keep::text(directory_id)?, publication)
					.await,
			)
			.await?
		} else {
			None
		};
		if standing.is_none() && holds(&same_name) {
			return Err(Error::Input("a same-name room is already held through another entrance; the selected publication cannot be confirmed".into()));
		}
		let held_elsewhere = standing.is_some();
		let id = self.enter_listing(directory, listing, standing).await?;
		let deadline = tokio::time::Instant::now() + std::time::Duration::from_secs(25);
		let mut pause = std::time::Duration::from_millis(100);
		loop {
			let snapshot = self.snapshot().await?;
			let room = snapshot
				.intent
				.room(&id)
				.ok_or_else(|| Error::Input("the joined room was removed".into()))?;
			if !held_elsewhere && !same_listing(room) {
				return Err(Error::Input(
					"the joined conversation no longer holds the requested publication".into(),
				));
			}
			if let Some((inbox, seat)) = room.on_roster()
				&& self
					.settled(self.workspace.room_membership_ready(inbox, seat).await)
					.await?
			{
				return Ok(id);
			}
			if !room.requests_membership() {
				return Err(Error::Input(
					"this session left the room or was asked to leave it, so its operator has to join it again".into(),
				));
			}
			if tokio::time::Instant::now() >= deadline {
				return Err(Error::Input("the session has requested membership but the room has not confirmed a seat; retrying the same listing reuses the request".into()));
			}
			tokio::time::sleep(pause).await;
			pause = (pause * 2).min(std::time::Duration::from_secs(1));
		}
	}

	/// Ask to be in the room `listing` names, through the conversation `held`
	/// for it or as one of its own.
	async fn enter_listing(
		&self,
		directory: &workspace::Directory,
		listing: &rooms_application::directory::RoomInfo,
		held: Option<workspace::Id>,
	) -> Result<String, Error> {
		let source = keep::fresh()?;
		let id = match held {
			Some(held) => held,
			None => workspace::Id::new(
				format!("listed:{}:{}", source.slot(), source.generation())
					.as_str()
					.into(),
			)
			.ok_or(Error::Malformed("invalid public conversation identity"))?,
		};
		let room = PublicRoomImport {
			id,
			directory: directory.id.clone(),
			name: listing.name.clone(),
			publication: listing.id.clone(),
			source,
			reconnect: workspace::Reconnect::Requested,
		};
		self.settled(self.workspace.join_listed_room(room, directory.access).await)
			.await
	}
}
