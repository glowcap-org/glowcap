//! Direct inbox vocabulary. Text stays borrowed until its receiver admits an
//! effect. Only accepted attachment and handed capability occurrences retain.
use crate::{
	archive::ShareKind,
	room::{
		ArgumentView,
		attachment::{self, Attachment, AttachmentArgument},
		line::{MAX_LINE_BYTES, MAX_MESSAGE_FILES},
		place::{self, Place},
	},
};
use alloc::vec::Vec;
pub mod event;
pub mod line;
pub mod numbers;
pub mod operation;
pub mod publication;
pub mod standing;
pub use crate::protocol_data::{DIRECT_READY as READY, DM, TYPING};
pub const RECIPROCAL_ROUTE_TIMEOUT_MS: u64 = 15_000;
pub const HAND_ROOM: &str = "handRoom";
pub const OFFER_ROOM: &str = "offerRoom";
pub const HAND_ARCHIVE: &str = "handArchive";
pub const OFFER_ARCHIVE: &str = "offerArchive";
/// The text and the reply, the files, and each part of the tail a direct line
/// can carry: previews, links, a session marker, an act, and its author's number.
pub const MAX_ARGUMENTS: usize = 2
	+ MAX_MESSAGE_FILES * attachment::RECORD_SPAN
	+ crate::open_graph::WIRE_FIELDS
	+ crate::room::links::WIRE_FIELDS
	+ place::WIRE_FIELDS
	+ crate::room::act::WIRE_FIELDS
	+ crate::room::number::WIRE_FIELDS;
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Error {
	Method,
	Fields,
	Line,
	Ended,
	NoReply,
	/// A line states a number its author already gave an earlier line.
	Repeated,
}
impl core::fmt::Display for Error {
	fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
		f.write_str(match self {
			Self::Method => "unknown direct inbox method",
			Self::Fields => "invalid direct inbox arguments",
			Self::Line => "a direct message needs text of at most 8192 bytes",
			Self::Ended => "the direct line is closed",
			Self::NoReply => "the direct line has no reciprocal inbox",
			Self::Repeated => "the direct line repeats the number of an earlier line",
		})
	}
}
impl core::error::Error for Error {}
#[derive(Debug)]
pub enum Notice<'a, C> {
	Message {
		text: &'a str,
		reply: Option<C>,
		previews: crate::open_graph::Selection,
		links: crate::room::links::LineLinks,
		place: Place,
		/// What the line does, when its author said and it reads.
		act: Option<crate::room::act::Act>,
		/// The number its author keeps the line under, when it states one.
		number: Option<crate::room::message::LineId>,
		attachments: Vec<Attachment<C>>,
	},
	Ready(C),
	Typing(bool),
	HandRoom {
		label: &'a str,
		room: C,
	},
	OfferRoom {
		label: &'a str,
		link: &'a str,
	},
	HandArchive {
		directory: &'a str,
		kind: ShareKind,
		conversation: Option<&'a str>,
		archive: C,
	},
	OfferArchive {
		directory: &'a str,
		kind: ShareKind,
		conversation: Option<&'a str>,
		link: &'a str,
	},
}
pub fn read<'a, A: AttachmentArgument>(verb: &str, args: &'a [A]) -> Result<Notice<'a, A::Capability>, Error> {
	let text = |at| args.get(at).and_then(ArgumentView::text).ok_or(Error::Fields);
	let cap = |at| {
		args.get(at)
			.and_then(AttachmentArgument::capability)
			.ok_or(Error::Fields)
	};
	match verb {
		READY if args.len() == 1 => Ok(Notice::Ready(cap(0)?.clone())),
		TYPING if args.len() == 1 => Ok(Notice::Typing(args[0].boolean().ok_or(Error::Fields)?)),
		HAND_ROOM if args.len() == 2 => Ok(Notice::HandRoom {
			label: text(0)?,
			room: cap(1)?.clone(),
		}),
		OFFER_ROOM if args.len() == 2 => Ok(Notice::OfferRoom {
			label: text(0)?,
			link: text(1)?,
		}),
		HAND_ARCHIVE | OFFER_ARCHIVE if args.len() == 4 => {
			let directory = text(0)?;
			let kind = ShareKind::parse(text(1)?).ok_or(Error::Fields)?;
			let conversation = if args[2].is_null() { None } else { Some(text(2)?) };
			if verb == HAND_ARCHIVE {
				Ok(Notice::HandArchive {
					directory,
					kind,
					conversation,
					archive: cap(3)?.clone(),
				})
			} else {
				Ok(Notice::OfferArchive {
					directory,
					kind,
					conversation,
					link: text(3)?,
				})
			}
		}
		DM => {
			let text = text(0).map_err(|_| Error::Line)?;
			if text.len() > MAX_LINE_BYTES {
				return Err(Error::Line);
			}
			// The slot after the text holds the reply capability, or `false` when
			// the line has none and a tail follows.
			let reply = cap(1).ok().cloned();
			let slot = reply.is_some() || args.get(1).is_some_and(|slot| slot.boolean() == Some(false));
			let (attachments, extension) = attachment::read_prefix_with_end(args, if slot { 2 } else { 1 });
			let tail = crate::room::tail::Tail::read(text, args.get(extension..).unwrap_or_default())
				.map_err(|_| Error::Line)?;
			Ok(Notice::Message {
				text,
				reply,
				previews: tail.previews,
				links: tail.links,
				place: crate::room::tail::direct_place(tail.place),
				act: tail.act,
				number: tail.number,
				attachments,
			})
		}
		READY | TYPING | HAND_ROOM | OFFER_ROOM | HAND_ARCHIVE | OFFER_ARCHIVE => Err(Error::Fields),
		_ => Err(Error::Method),
	}
}
