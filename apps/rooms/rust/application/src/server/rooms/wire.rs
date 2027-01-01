//! Room request decoding and member notices in the shape `room::inbox::read`
//! parses. File records need a capability minted on the hearing member's
//! connection, so the adapter supplies the encoder, one blob at a time.
use super::notice::{Blob, Notice, Tell};
use crate::room::{
	DataEncoder,
	inbox::{AUTHORITY_CHANGED, ENDED, POLICY_CHANGED, ROOM},
	message::ChangeKind,
};
use alloc::{string::String, sync::Arc, vec::Vec};

/// Decode a membership's attachment request. Shape errors and a room refusing
/// a file description have different wire outcomes. Generic file parsing does
/// not choose the membership protocol's refusal code.
pub fn attachment<A: crate::room::ArgumentView>(
	len: usize,
	at: impl Fn(usize) -> Option<A>,
) -> Result<crate::files::FileDescription, super::Refusal> {
	use crate::{
		failure::FailureCode,
		files::{FileDescription, FileError},
	};
	let shape = || super::Refusal::plain("attach needs a name, mime type, size, and optional image dimensions");
	if len != 3 && len != 5 {
		return Err(shape());
	}
	let name = at(0).ok_or_else(shape)?;
	let mime = at(1).ok_or_else(shape)?;
	let natural = |index| {
		at(index)
			.and_then(|arg| arg.integer())
			.and_then(|n| u64::try_from(n).ok())
	};
	let (Some(name), Some(mime), Some(size)) = (name.text(), mime.text(), natural(2)) else {
		return Err(shape());
	};
	let (width, height) = if len == 5 {
		(natural(3).ok_or_else(shape)?, natural(4).ok_or_else(shape)?)
	} else {
		(0, 0)
	};
	FileDescription::parse(name, mime, size, width, height).map_err(|error| {
		super::Refusal::coded(
			FailureCode::AttachmentRefused,
			match error {
				FileError::Size => "file exceeds the room attachment limit",
				FileError::NameCharacters => crate::files::NAME_CHARACTERS,
				_ => "room attachment description is invalid",
			},
		)
	})
}

pub trait Encoder: DataEncoder {
	type Error;
	/// A capability for `blob` on the hearing connection.
	fn blob(&mut self, blob: &Blob) -> Result<Self::Value, Self::Error>;
}

/// The method of an inbox that takes `notice`.
pub fn verb(notice: &Notice) -> &'static str {
	match notice {
		Notice::Receipt { .. } => crate::room::receipt::TAG,
		Notice::ReceiptRejected(_) => crate::room::receipt::REJECTED,
		_ => crate::room::inbox::NOTIFY,
	}
}

/// Consecutive recipients that can use one set of arguments. Only an ordinary
/// line without files is independent of the connection and subscriber. Keep
/// delivery order even when a receipt splits a broadcast.
pub fn batches<C, R>(tells: &[Tell<C, R>]) -> impl Iterator<Item = &[Tell<C, R>]> {
	tells.chunk_by(|a, b| match (&a.notice, &b.notice) {
		(
			Notice::Line { line, marker, files },
			Notice::Line {
				line: other,
				marker: change,
				files: attachments,
			},
		) => files.is_empty() && attachments.is_empty() && marker == change && Arc::ptr_eq(line, other),
		_ => false,
	})
}

/// The arguments one notice carries: the display line first, its tag and
/// structured fields after. A line copies its sender and text once each,
/// straight from the shared body into the wire value. The room notices
/// render their sentence through `Notice::said`.
pub fn arguments<E: Encoder>(notice: &Notice, e: &mut E) -> Result<Vec<E::Value>, E::Error> {
	let mut out = Vec::new();
	match notice {
		Notice::ReceiptRejected(request) => out.push(e.integer(*request)),
		Notice::Line { line, marker, files }
		| Notice::CorrelatedLine {
			line, marker, files, ..
		} => {
			out.push(e.text(line.from.clone()));
			out.push(e.text(line.text.clone()));
			if let Some((kind, id)) = marker {
				out.push(e.text(kind.wire_tag().into()));
				out.push(e.integer(id.get()));
			}
			if marker.is_none_or(|(kind, _)| kind != ChangeKind::Edited && kind != ChangeKind::Withdrawn) {
				attachments(files, e, &mut out)?;
			}
			let operation = match notice {
				Notice::CorrelatedLine { operation, .. } => Some(operation.as_str()),
				_ => None,
			};
			let carried = crate::room::tail::Line {
				previews: &line.previews,
				links: &line.links,
				place: line.place,
				act: line.act.as_ref(),
				author: line.author,
			};
			crate::room::tail::notice(e, carried, operation, &mut out);
			return Ok(out);
		}
		Notice::Receipt {
			request,
			line,
			id,
			normalized,
			files,
		} => {
			out.push(e.integer(*request));
			out.push(e.integer(id.get()));
			out.push(e.text(line.from.clone()));
			out.push(if *normalized {
				e.text(line.text.clone())
			} else {
				e.boolean(false)
			});
			out.push(if line.previews.is_empty() {
				e.boolean(false)
			} else {
				e.text(line.previews.encode())
			});
			attachments(files, e, &mut out)?;
		}
		Notice::Roster(names) => {
			out.push(e.text(ROOM.into()));
			out.push(e.text(notice.said().into_owned()));
			out.push(e.text(crate::protocol_data::ROSTER.into()));
			for name in names {
				out.push(e.text(name.clone()));
			}
		}
		Notice::Join { nick, .. } | Notice::Leave { nick, .. } => {
			out.push(e.text(ROOM.into()));
			out.push(e.text(notice.said().into_owned()));
			out.push(
				e.text(
					match notice {
						Notice::Join { .. } => crate::protocol_data::JOIN,
						_ => crate::protocol_data::LEAVE,
					}
					.into(),
				),
			);
			out.push(e.text(nick.clone()));
		}
		Notice::Offline { names, .. } | Notice::OfflineRoster(names) => {
			out.push(e.text(ROOM.into()));
			out.push(e.text(notice.said().into_owned()));
			out.push(e.text(crate::protocol_data::OFFLINE.into()));
			for name in names.iter() {
				out.push(e.text(name.clone()));
			}
		}
		Notice::Forgotten(nick) => {
			out.push(e.text(ROOM.into()));
			out.push(e.text(String::new()));
			out.push(e.text(crate::protocol_data::LEAVE.into()));
			out.push(e.text(nick.clone()));
		}
		Notice::Watching(count) => {
			out.push(e.text(ROOM.into()));
			out.push(e.text(String::new()));
			out.push(e.text(crate::protocol_data::WATCHING.into()));
			out.push(e.integer(*count as u64));
		}
		Notice::ThreadPublicationsChanged => {
			out.push(e.text(ROOM.into()));
			out.push(e.text(String::new()));
			out.push(e.text(crate::room::threads::PUBLICATIONS_CHANGED.into()));
		}
		Notice::AuthorPresenceChanged => {
			out.push(e.text(ROOM.into()));
			out.push(e.text(String::new()));
			out.push(e.text(crate::room::author::PRESENCE_CHANGED.into()));
		}
		Notice::Profiles(entries) => {
			out.reserve(3 + entries.len() * 3);
			out.push(e.text(ROOM.into()));
			out.push(e.text(String::new()));
			out.push(e.text(crate::protocol_data::PROFILES.into()));
			for (name, profile) in entries.iter() {
				out.push(e.text(name.clone()));
				out.push(e.text(profile.kind.as_str().into()));
				out.push(e.text(profile.about().into()));
			}
		}
		Notice::Profile { nick, profile } => {
			out.push(e.text(ROOM.into()));
			out.push(e.text(String::new()));
			out.push(e.text(crate::room::profile::TAG.into()));
			out.push(e.text(nick.clone()));
			out.push(e.text(profile.as_ref().map_or("", |p| p.kind.as_str()).into()));
			out.push(e.text(profile.as_ref().map_or("", |p| p.about()).into()));
		}
		Notice::Away { nick, why } => {
			out.push(e.text(ROOM.into()));
			out.push(e.text(notice.said().into_owned()));
			out.push(e.text(crate::protocol_data::AWAY.into()));
			out.push(e.text(nick.clone()));
			out.push(e.text(why.clone()));
		}
		Notice::Subject { subject, .. } => {
			out.push(e.text(ROOM.into()));
			out.push(e.text(notice.said().into_owned()));
			out.push(e.text(crate::protocol_data::SUBJECT.into()));
			out.push(e.text(subject.description().into()));
			out.extend(subject.link().map(|link| e.text(link.into())));
		}
		Notice::Listed(listed) => {
			out.push(e.text(ROOM.into()));
			out.push(e.text(String::new()));
			out.push(
				e.text(
					if *listed {
						crate::protocol_data::LISTED
					} else {
						crate::protocol_data::UNLISTED
					}
					.into(),
				),
			);
			out.push(e.boolean(false));
		}
		Notice::Carries(carries) => {
			out.push(e.text(ROOM.into()));
			out.push(e.text(String::new()));
			out.push(e.text(crate::room::carries::TAG.into()));
			for word in carries.words() {
				out.push(e.text(word));
			}
		}
		Notice::Typing { nick, on } => {
			out.push(e.text(ROOM.into()));
			out.push(e.text(String::new()));
			out.push(e.text(crate::protocol_data::TYPING.into()));
			out.push(e.text(nick.clone()));
			out.push(e.boolean(*on));
		}
		Notice::Said(_) => {
			out.push(e.text(ROOM.into()));
			out.push(e.text(notice.said().into_owned()));
		}
		Notice::Ended(_) => {
			out.push(e.text(ROOM.into()));
			out.push(e.text(notice.said().into_owned()));
			out.push(e.text(ENDED.into()));
		}
		Notice::AuthorityChanged { kind, token } => {
			out.push(e.text(ROOM.into()));
			out.push(e.text(String::new()));
			out.push(e.text(AUTHORITY_CHANGED.into()));
			out.push(e.text(kind.wire().into()));
			out.push(e.text(token.clone()));
			out.push(e.boolean(false));
		}
		Notice::PolicyChanged(policy) => {
			out.push(e.text(ROOM.into()));
			out.push(e.text(String::new()));
			out.push(e.text(POLICY_CHANGED.into()));
			for mode in policy.modes() {
				out.push(e.text(mode.into()));
			}
		}
	}
	Ok(out)
}

fn attachments<E: Encoder>(files: &[Blob], e: &mut E, out: &mut Vec<E::Value>) -> Result<(), E::Error> {
	for blob in files {
		let capability = e.blob(blob)?;
		crate::room::attachment::append(e, blob.description(), capability, out);
	}
	Ok(())
}
