//! Public-room intent retains the exact directory and publication for reopening.
use super::*;
use rooms_application::fields::{List, Text};
use serde::{Deserialize, Serialize};

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct PublicRoomImport {
	/// The conversation it becomes, or the one already held for this room.
	pub id: workspace::Id,
	pub directory: workspace::Id,
	pub name: Text<32, true>,
	pub publication: Text<128, true>,
	pub source: custody::FieldKey<custody::SessionAccess>,
	/// How it is entered: to watch, or under a name.
	pub reconnect: workspace::Reconnect,
}
impl PublicRoomImport {
	pub fn into_room(self, access: custody::FieldKey<custody::DirectoryAccess>) -> workspace::Room {
		workspace::Room {
			kind: workspace::RoomKind::Room,
			id: self.id,
			directory: self.directory,
			name: self.name,
			source: Some(self.source),
			inbox: None,
			entering: None,
			access: None,
			accepted: None,
			public_entry: Some(workspace::PublicEntry { access }),
			publication: Some(self.publication),
			identity: None,
			seat: None,
			seat_kind: None,
			watching: false,
			subject: None,
			files: None,
			lines: List::default(),
			moderator: None,
			control: None,
			reconnect: self.reconnect,
			profile: Default::default(),
			audience: Default::default(),
			standing: None,
			draft: Text::default(),
			thread_drafts: Default::default(),
		}
	}

	pub fn retained_bytes(&self) -> usize {
		size_of::<Self>()
			+ self.id.text().heap_bytes()
			+ self.directory.text().heap_bytes()
			+ self.name.text().heap_bytes()
			+ self.publication.text().heap_bytes()
	}
}
/// One validated standing link received through a room membership.
#[derive(Serialize)]
pub struct RoomThreadPublication {
	pub word: String,
	pub author: rooms_application::room::author::Author,
	pub nick: String,
	pub kind: String,
	pub link: String,
}

impl<D: Deadline + Clone> Workspace<D> {
	/// Read standing links through the existing exact room membership facade.
	/// No part of the response uses the message history.
	pub async fn room_thread_publications(
		&self,
		seat: custody::Coordinate,
	) -> Result<Vec<RoomThreadPublication>, Error> {
		use rooms_application::room::{
			author::Author,
			inbox::valid_nick,
			links::LineLink,
			place::ThreadWord,
			threads::{MAX_OPEN, PUBLICATION_PAGE, PUBLICATIONS},
		};
		let selected = serde_json::to_string(&seat).map_err(|_| loam::refusal("invalid room seat coordinate"))?;
		let offered = self.call("room-author-reader", &[selected.into()]).await?;
		if offered == Argument::Void {
			return Err(loam::refusal("this room membership has ended").into());
		}
		let reader = Self::capability(&offered)?;
		let mut accepted = Vec::new();
		let mut after = None;
		for _ in 0..=MAX_OPEN / PUBLICATION_PAGE {
			let args: Vec<_> = after
				.map(|word: ThreadWord| word.to_string().into())
				.into_iter()
				.collect();
			let response = self
				.caller
				.call(
					&reader,
					PUBLICATIONS,
					&args,
					"the room did not provide its standing links",
				)
				.await?;
			let Some(rows) = response.as_list().filter(|rows| rows.len() <= PUBLICATION_PAGE) else {
				return Err(loam::refusal("invalid standing links page").into());
			};
			for row in rows {
				let parsed = (|| {
					let [word, author, nick, kind, link] = row.as_list()? else {
						return None;
					};
					let word = ThreadWord::new(word.as_str()?).ok()?;
					let author = Author::parse(author.as_str()?)?;
					let nick = nick.as_str().filter(|nick| valid_nick(nick))?;
					let link = LineLink::new(kind.as_str()?, link.as_str()?).ok()?;
					Some((word, author, nick, link))
				})();
				let Some((word, author, nick, link)) =
					parsed.filter(|(word, _, _, _)| after.is_none_or(|after| *word > after))
				else {
					return Err(loam::refusal("invalid standing link row").into());
				};
				if accepted.len() == MAX_OPEN {
					return Err(loam::refusal("too many standing links").into());
				}
				after = Some(word);
				accepted.push(RoomThreadPublication {
					word: word.to_string(),
					author,
					nick: nick.into(),
					kind: link.kind().as_str().into(),
					link: link.link().into(),
				});
			}
			if rows.len() < PUBLICATION_PAGE {
				return Ok(accepted);
			}
		}
		Err(loam::refusal("too many standing links").into())
	}
}

impl<D: Deadline + Clone> Workspace<D> {
	/// Read the comparison identity from the exact live seat the workspace holds.
	/// Pin presence to the current seat instead of following later room selections.
	pub async fn room_author_presence(
		&self,
		seat: custody::Coordinate,
	) -> Result<Option<RoomAuthorPresence<D>>, Error> {
		let selected = coordinate_text(seat)?;
		let offered = self.call("room-author-reader", &[selected.into()]).await?;
		if matches!(offered, Argument::Void) {
			return Ok(None);
		}
		Ok(Some(RoomAuthorPresence {
			caller: self.caller.clone(),
			reference: Self::capability(&offered)?,
		}))
	}

	pub async fn room_author(&self, seat: custody::Coordinate) -> Result<Option<String>, Error> {
		use rooms_application::room::author::{Author, READ};
		let selected = serde_json::to_string(&seat).map_err(|_| loam::refusal("invalid room seat coordinate"))?;
		let offered = self.call("room-author-reader", &[selected.into()]).await?;
		if matches!(offered, Argument::Void) {
			return Ok(None);
		}
		let reader = Self::capability(&offered)?;
		let answer = self
			.caller
			.call(&reader, READ, &[], "the room did not identify its seat")
			.await?;
		let value = answer
			.as_str()
			.filter(|value| Author::parse(value).is_some())
			.ok_or_else(|| loam::refusal("invalid room author"))?;
		Ok(Some(value.into()))
	}

	/// Read one live membership through a single-method facade. Validate the
	/// room's reply before any peer-supplied names or descriptions reach the caller.
	pub async fn room_members(
		&self,
		conversation: &str,
	) -> Result<Option<Vec<rooms_application::room::profile::Entry<String>>>, Error> {
		use rooms_application::{
			room::{
				inbox::{nick_key, valid_nick},
				profile::{Entry, MemberKind, valid_about},
			},
			server::rooms::MAX_ROOM_MEMBERS,
		};
		let offered = self.call("room-members-reader", &[conversation.into()]).await?;
		if matches!(offered, Argument::Void) {
			return Ok(None);
		}
		let reader = Self::capability(&offered)?;
		let answer = self
			.caller
			.call(
				&reader,
				rooms_application::protocol_data::ROOM_MEMBERS,
				&[],
				"the room did not provide its live membership",
			)
			.await?;
		let malformed = || loam::refusal("invalid room members reply");
		let Argument::List(rows) = answer else {
			return Err(malformed().into());
		};
		if rows.is_empty() || rows.len() > MAX_ROOM_MEMBERS {
			return Err(malformed().into());
		}
		let mut seen = std::collections::BTreeSet::new();
		rows.into_iter()
			.map(|row| {
				let Argument::List(fields) = row else {
					return Err(malformed().into());
				};
				let [Argument::String(name), Argument::String(kind), Argument::String(about)] =
					<[Argument; 3]>::try_from(fields).map_err(|_| malformed())?
				else {
					return Err(malformed().into());
				};
				let member_kind = MemberKind::parse(&kind).ok_or_else(malformed)?;
				if !valid_nick(&name) || !valid_about(&about) || !seen.insert(nick_key(&name)) {
					return Err(malformed().into());
				}
				Ok(Entry {
					name,
					member_kind,
					about,
				})
			})
			.collect::<Result<_, _>>()
			.map(Some)
	}

	/// A retained seat is ready only while its exact worker is active and its
	/// original participation grant still admits the readiness check.
	pub async fn room_membership_ready(
		&self,
		inbox: custody::FieldKey<custody::RoomInbox>,
		seat: custody::FieldKey<custody::RoomSeat>,
	) -> Result<bool, Error> {
		let keys =
			serde_json::to_string(&(inbox, seat)).map_err(|_| loam::refusal("invalid room readiness selection"))?;
		let args = [keys.into()];
		let offered = self.call("room-membership-reader", &args).await?;
		if matches!(offered, Argument::Void) {
			return Ok(false);
		}
		let reader = Self::capability(&offered)?;
		let reply = self
			.caller
			.call(
				&reader,
				"room-membership-ready",
				&args,
				"the room membership worker did not answer",
			)
			.await?;
		match reply {
			Argument::Boolean(ready) => Ok(ready),
			_ => Err(loam::refusal("invalid room readiness reply").into()),
		}
	}
	/// Join one exact publication through the held directory. The session constructs
	/// the new room and saves this invoking grant as its membership source.
	pub async fn join_listed_room(
		&self,
		selection: PublicRoomImport,
		access: custody::FieldKey<custody::DirectoryAccess>,
	) -> Result<String, Error> {
		let selection =
			serde_json::to_string(&(selection, access)).map_err(|_| loam::refusal("invalid room selection"))?;
		let reply = self
			.call("join-listed-room", &[selection.into(), self.reference.clone().into()])
			.await?;
		reply
			.as_str()
			.map(str::to_owned)
			.ok_or_else(|| loam::refusal("invalid joined conversation").into())
	}

	/// Retain one complete candidate and its actual invoking source. Acquisition
	/// installs them atomically. Membership belongs to the managed supervisor.
	/// The public directory row supplies held authority, while the exact listing
	/// publication supplies the generation. No accepted visit is persisted.
	pub async fn prepare_public_room(
		&self,
		expected: u64,
		selected: PublicRoomImport,
	) -> Result<Acquisition<D>, Error> {
		let mut snapshot = self.snapshot().await?;
		if snapshot.revision != expected {
			return Err(Error::WorkspaceConflict);
		}
		if snapshot
			.intent
			.conversations
			.as_slice()
			.iter()
			.any(|row| row.id() == &selected.id)
		{
			return Err(loam::refusal("public room selection is already installed").into());
		}
		let access = snapshot
			.intent
			.directories
			.as_slice()
			.iter()
			.find(|row| row.id == selected.directory)
			.ok_or_else(|| loam::refusal("public room directory is no longer held"))?
			.access;
		let source = selected.source;
		let room = selected.into_room(access);
		snapshot
			.intent
			.conversations
			.try_push(workspace::Conversation::Room(Box::new(room)))
			.map_err(|_| loam::refusal("workspace conversations are full"))?;
		Ok(self.prepare_acquisition(
			expected,
			vec![Import {
				coordinate: custody::Coordinate {
					role: custody::Role::SessionAccess,
					key: source.retag(),
				},
				reference: self.reference.clone(),
				uri: None,
			}],
			&[],
			&snapshot.intent,
		)?)
	}
}

/// Exact current room-seat access to an authoritative scalar presence read.
pub struct RoomAuthorPresence<D> {
	caller: super::Caller<D>,
	reference: glowcap::Ref,
}

impl<D: Deadline> RoomAuthorPresence<D> {
	pub async fn get(
		&self,
		author: rooms_application::room::author::Author,
	) -> Result<rooms_application::server::rooms::author_presence::Presence, Error> {
		use rooms_application::{
			fields::MAX_SAFE_INTEGER,
			server::rooms::author_presence::{Presence, READ},
		};
		let answer = self
			.caller
			.call(
				&self.reference,
				READ,
				&[author.to_string().into()],
				"the room did not answer author presence",
			)
			.await?;
		match answer {
			Argument::Void => Ok(Presence::Unknown),
			Argument::Boolean(true) => Ok(Presence::Online),
			Argument::Integer(stamp) if stamp > 0 && (stamp as u64) <= MAX_SAFE_INTEGER => {
				Ok(Presence::Offline(stamp as u64))
			}
			_ => Err(loam::refusal("invalid room author presence").into()),
		}
	}
}
