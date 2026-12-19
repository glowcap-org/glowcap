//! Workspace gestures change one admitted candidate without invoking upstream
//! authority. The runtime commits the candidate and its terminal receipt together.
mod departure;
mod selection;
use super::{
	custody::{Custody, References},
	workspace::{self, Conversation, Intent},
};
use crate::{
	fields::Text,
	room::{ArgumentView, place::ThreadWord},
	session::{
		checkpoint::commands::{Command, results},
		command::{Request, Route},
	},
};
use alloc::vec::Vec;
pub use departure::{retire_authority, retire_membership, retire_publication, retire_room_control};
pub use selection::ArchiveSelection;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Refusal {
	Arguments,
	Missing,
	Capacity,
	/// The room keeps a draft for as many threads as it can hold open.
	ThreadDraftsFull,
	/// Opening the row would give its registration a second open row.
	DirectOpen,
}

/// These routes change local intent and custody. Checked imports and external
/// effects have separate admission owners even when they also change intent.
pub fn recognizes(route: Route) -> bool {
	matches!(
		route,
		Route::Checkpoint(
			Command::ClearWorkspace
				| Command::SetDraft
				| Command::Select
				| Command::DismissInvitation
				| Command::SetStanding
				| Command::ChooseDirectoryNickname
				| Command::ChooseHomeDirectory
				| Command::SetDirectoryStanding
				| Command::SetRoomAudience
				| Command::SetRoomStanding
				| Command::SetRoomProfile
				| Command::DeclareBot
				| Command::SetEffectiveStanding
				| Command::SetIgnoredNames
				| Command::SetIgnoredName
				| Command::ChooseHistoryRetention
				| Command::ChooseConnection
				| Command::CloseDirect
				| Command::LeaveConversation
				| Command::LeaveDirectory
				| Command::DropRoomModerator
				| Command::DropRoomManager
				| Command::SelectArchive
				| Command::ReplaceOperationsCapabilities
				| Command::ReplaceOperationsBundle
				| Command::OpenDirect
		) | Route::Result(
			results::Command::TakeRoomLink | results::Command::TakeRoomModerator | results::Command::TakeRoomManager
		)
	)
}
fn field<const LIMIT: usize>(text: &str) -> Result<Text<LIMIT>, Refusal> {
	Text::new(text.into()).ok_or(Refusal::Capacity)
}
fn enabled(text: &str) -> Result<bool, Refusal> {
	match text {
		"true" => Ok(true),
		"false" => Ok(false),
		_ => Err(Refusal::Arguments),
	}
}
fn conversation<'a>(intent: &'a mut Intent, id: &str) -> Result<&'a mut Conversation, Refusal> {
	intent
		.conversations
		.as_mut_slice()
		.iter_mut()
		.find(|row| row.id().text().as_str() == Some(id))
		.ok_or(Refusal::Missing)
}

/// Mutate only a callback-owned candidate. Any refusal discards that candidate.
/// Callers must never pass committed state. Argument views borrow admitted
/// request text. This bounded spine stores no additional argument strings.
pub fn apply<R: References>(
	request: &Request<'_, impl ArgumentView>,
	intent: &mut Intent,
	custody: &mut Custody<R>,
) -> Result<(), Refusal> {
	let args: Vec<_> = request.args().collect();
	match (request.route(), args.as_slice()) {
		(Route::Checkpoint(Command::ChooseDirectoryNickname), [id, nick, allocation]) => {
			if !nick.is_empty() && !crate::room::inbox::valid_nick(nick) {
				return Err(Refusal::Arguments);
			}
			let allocation =
				crate::directory::registration::NicknameAllocation::parse(allocation).ok_or(Refusal::Arguments)?;
			let row = intent
				.directories
				.as_mut_slice()
				.iter_mut()
				.find(|row| row.id.text().as_str() == Some(*id))
				.ok_or(Refusal::Missing)?;
			row.nick = Text::new((*nick).into()).ok_or(Refusal::Capacity)?;
			row.nick_allocation = allocation;
			row.assigned_nick = None;
		}
		// One held directory, or none for "", carries the home mark.
		(Route::Checkpoint(Command::ChooseHomeDirectory), [id]) => {
			let rows = intent.directories.as_mut_slice();
			if !id.is_empty() && !rows.iter().any(|row| row.id.text().as_str() == Some(*id)) {
				return Err(Refusal::Missing);
			}
			for row in rows {
				row.home = row.id.text().as_str() == Some(*id);
			}
		}
		(Route::Checkpoint(Command::OpenDirect), [raw]) => {
			let mut next: workspace::Direct = crate::fields::json_object(raw).map_err(|_| Refusal::Arguments)?;
			if next.closed
				|| next.access.is_none()
				|| !next.peer.text().as_str().is_some_and(crate::room::inbox::valid_nick)
			{
				return Err(Refusal::Arguments);
			}
			let position = intent
				.conversations
				.as_slice()
				.iter()
				.position(|row| row.id() == &next.id);
			if let Some(position) = position {
				let Conversation::Direct(existing) = &intent.conversations.as_slice()[position] else {
					return Err(Refusal::Arguments);
				};
				if existing.directory != next.directory || existing.peer != next.peer || existing.access != next.access
				{
					return Err(Refusal::Arguments);
				}
				// Selecting a row already open keeps it. Reopening one gives its
				// registration no second open row.
				if existing.closed && intent.reaches_another(existing) {
					return Err(Refusal::DirectOpen);
				}
				if let Conversation::Direct(existing) = &mut intent.conversations.as_mut_slice()[position] {
					existing.closed = false;
				}
				intent.active = Some(next.id);
			} else {
				if intent.reaches_another(&next) {
					return Err(Refusal::DirectOpen);
				}
				intent.active = Some(next.id.clone());
				// Opening selects existing checked custody; it cannot import a bearer.
				next.draft = field("")?;
				intent
					.conversations
					.try_push(Conversation::Direct(alloc::boxed::Box::new(next)))
					.map_err(|_| Refusal::Capacity)?;
			}
		}
		(
			route @ (Route::Checkpoint(
				Command::SelectArchive | Command::ReplaceOperationsCapabilities | Command::ReplaceOperationsBundle,
			)
			| Route::Result(
				results::Command::TakeRoomLink
				| results::Command::TakeRoomModerator
				| results::Command::TakeRoomManager,
			)),
			_,
		) => selection::apply(route, &args, intent, custody)?,
		(
			Route::Checkpoint(
				command @ (Command::LeaveConversation
				| Command::LeaveDirectory
				| Command::DropRoomModerator
				| Command::DropRoomManager),
			),
			_,
		) => {
			departure::apply(command, &args, intent, custody)?;
		}
		(Route::Checkpoint(Command::ClearWorkspace), []) => {
			// Move the old topology out once. The canonical coordinate walk
			// derives retirement at its owner without a page-sized client list.
			// Saved independent management and admitted erasure survive reset.
			let mut old = core::mem::replace(intent, Intent::empty());
			intent.accesses = core::mem::take(&mut old.accesses);
			intent.keep_history = old.keep_history;
			intent.connection = old.connection;
			intent.history_erasure = old.history_erasure.take();
			departure::release(intent, custody, old.coordinates());
		}
		(Route::Checkpoint(Command::SetDraft), [id, text]) => {
			let draft = field(text)?;
			match conversation(intent, id)? {
				Conversation::Room(row) => row.draft = draft,
				Conversation::Direct(row) => row.draft = draft,
			}
		}
		// A room keeps a draft for each of its threads. A direct conversation
		// is its own agent's thread, so it keeps only its draft.
		(Route::Checkpoint(Command::SetDraft), [id, text, word]) => {
			let draft = field(text)?;
			let word = ThreadWord::new(word).map_err(|_| Refusal::Arguments)?;
			let Conversation::Room(row) = conversation(intent, id)? else {
				return Err(Refusal::Arguments);
			};
			row.set_thread_draft(word, draft)
				.map_err(|_| Refusal::ThreadDraftsFull)?;
		}
		(Route::Checkpoint(Command::Select), []) => intent.active = None,
		(Route::Checkpoint(Command::Select), [id]) => {
			let id = conversation(intent, id)?.id().clone();
			intent.active = Some(id);
		}
		(Route::Checkpoint(Command::DismissInvitation), [id]) => {
			let at = intent
				.invitations
				.0
				.iter()
				.position(|row| row.id.text().as_str() == Some(id))
				.ok_or(Refusal::Missing)?;
			let row = intent.invitations.0.remove(at);
			departure::release(intent, custody, row.coordinates());
		}
		(Route::Checkpoint(Command::SetStanding), [text]) => intent.standing = field(text)?,
		(Route::Checkpoint(Command::SetDirectoryStanding), [id, rest @ ..]) if rest.len() <= 1 => {
			let standing = rest.first().map(|text| field(text)).transpose()?;
			intent
				.directories
				.as_mut_slice()
				.iter_mut()
				.find(|row| row.id.text().as_str() == Some(id))
				.ok_or(Refusal::Missing)?
				.standing = standing;
		}
		(Route::Checkpoint(Command::SetRoomProfile), [id, kind, about]) => {
			let profile = crate::room::profile::MemberProfile::parse(kind, about).ok_or(Refusal::Arguments)?;
			let Conversation::Room(row) = conversation(intent, id)? else {
				return Err(Refusal::Missing);
			};
			row.profile = profile;
		}
		(Route::Checkpoint(Command::DeclareBot), [id, model]) => {
			let Conversation::Room(row) = conversation(intent, id)? else {
				return Err(Refusal::Missing);
			};
			let model = crate::room::profile::PublicModel::parse(model).ok_or(Refusal::Arguments)?;
			row.profile.declare_bot(model);
		}
		(Route::Checkpoint(Command::SetRoomAudience), [id, names @ ..]) => {
			let Conversation::Room(room) = conversation(intent, id)? else {
				return Err(Refusal::Missing);
			};
			room.audience = crate::room::audience::Audience::from_names(names).ok_or(Refusal::Arguments)?;
		}
		(Route::Checkpoint(Command::SetRoomStanding), [id, rest @ ..]) if rest.len() <= 1 => {
			let standing = rest.first().map(|text| field(text)).transpose()?;
			let Conversation::Room(row) = conversation(intent, id)? else {
				return Err(Refusal::Missing);
			};
			row.standing = standing;
		}
		(Route::Checkpoint(Command::SetEffectiveStanding), [id, text]) => {
			let value = field(text)?;
			let Conversation::Room(room) = conversation(intent, id)? else {
				return Err(Refusal::Missing);
			};
			if room.standing.is_some() {
				room.standing = Some(value);
			} else {
				let directory = room.directory.clone();
				let directory = intent
					.directories
					.as_mut_slice()
					.iter_mut()
					.find(|row| row.id == directory)
					.ok_or(Refusal::Missing)?;
				if directory.standing.is_some() {
					directory.standing = Some(value);
				} else {
					intent.standing = value;
				}
			}
		}
		(Route::Checkpoint(Command::SetIgnoredNames), [json]) => {
			intent.ignored = serde_json::from_str(json).map_err(|_| Refusal::Arguments)?;
		}
		(Route::Checkpoint(Command::SetIgnoredName), [name, toggle]) => {
			let name = field::<4096>(name)?.text().lowercase();
			if enabled(toggle)? {
				if !intent
					.ignored
					.as_slice()
					.iter()
					.any(|entry| entry.text().lowercase() == name)
				{
					intent
						.ignored
						.try_push(Text::new(name).ok_or(Refusal::Capacity)?)
						.map_err(|_| Refusal::Capacity)?;
				}
			} else {
				intent.ignored.0.retain(|entry| entry.text().lowercase() != name);
			}
		}
		(Route::Checkpoint(Command::ChooseHistoryRetention), [toggle]) => intent.keep_history = enabled(toggle)?,
		(Route::Checkpoint(Command::ChooseConnection), [mode]) => {
			let connection = match *mode {
				"fastest" => workspace::Connection::Fastest,
				"webrtc" => workspace::Connection::Webrtc,
				"relay" => workspace::Connection::Relay,
				_ => return Err(Refusal::Arguments),
			};
			intent.connection = connection;
		}
		(Route::Checkpoint(Command::CloseDirect), [id]) => {
			let Conversation::Direct(row) = conversation(intent, id)? else {
				return Err(Refusal::Missing);
			};
			row.closed = true;
		}
		_ => return Err(Refusal::Arguments),
	}
	Ok(())
}
