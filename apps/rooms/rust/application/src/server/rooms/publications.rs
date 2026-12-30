//! Standing links in a room's open threads. A reader reaches them through
//! its seat, while the hosted object remains live, independently of its opening line.
use super::{Effects, MembershipKey, Notice, Refusal, RoomKey, Rooms};
use crate::{
	failure::FailureCode,
	room::{
		author::Author,
		links::LineLink,
		place::ThreadWord,
		threads::{PublicationIncarnation, PublicationKey, PublishRefusal},
	},
};

/// One publication and the exact seat the room attributes it to.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ThreadPublication<'a> {
	pub word: ThreadWord,
	pub author: Author,
	pub nick: &'a str,
	pub link: &'a LineLink,
}

impl<C: Copy + Ord, R: Clone> Rooms<C, R> {
	/// Read the standing links through a live seat, including an observer's.
	pub fn thread_publications(
		&self,
		key: &RoomKey,
		seat: MembershipKey,
	) -> Result<impl Iterator<Item = ThreadPublication<'_>>, Refusal> {
		self.membership_kind(key, seat)?;
		let room = &self.rooms[key];
		Ok(room.threads.publications().filter_map(|(word, author, link)| {
			let member = room.members.iter().find(|member| member.author == author)?;
			Some(ThreadPublication {
				word,
				author,
				nick: member.nick.as_deref()?,
				link,
			})
		}))
	}

	/// Publish or replace a link through the exact authorized seat.
	/// The link is opaque to the room, and readers get precisely this link.
	pub fn publish_thread<M: Send + Sync + 'static>(
		&mut self,
		key: &RoomKey,
		seat: MembershipKey,
		publication: &PublicationKey,
		link: LineLink,
		start: impl FnOnce(PublicationIncarnation) -> M,
	) -> Result<Effects<C, R>, Refusal> {
		self.require_speaker(key, seat)?;
		let author = self.membership_author(key, seat)?;
		let room = self
			.rooms
			.get_mut(key)
			.ok_or_else(|| Refusal::coded(FailureCode::NotRoomMember, "this room membership has ended"))?;
		let changed = room
			.threads
			.publish(publication, author, link, start)
			.map_err(|why| match why {
				PublishRefusal::NotOpen => {
					Refusal::coded(FailureCode::ThreadNotOpen, "that thread is not open in this room")
				}
				PublishRefusal::OtherSeat => Refusal::plain("another room seat publishes for this thread"),
			})?;
		let mut effects = Effects::said();
		if changed {
			self.broadcast(key, &mut effects, Notice::ThreadPublicationsChanged, None);
		}
		Ok(effects)
	}

	/// End only the publication whose monitor completed. A later publication
	/// through the same seat has its own incarnation.
	pub fn end_thread_publication(
		&mut self,
		key: &RoomKey,
		word: ThreadWord,
		incarnation: &PublicationIncarnation,
	) -> Effects<C, R> {
		let mut effects = Effects::said();
		if self
			.rooms
			.get_mut(key)
			.is_some_and(|room| room.threads.end_publication(word, incarnation))
		{
			self.broadcast(key, &mut effects, Notice::ThreadPublicationsChanged, None);
		}
		effects
	}
}
