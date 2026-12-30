//! Outgoing recording captures admission inputs, then follows exact line custody.
use super::allocation;
use super::{State, records, results::Settlement};
use glowcap::{
	Argument, Ref, Result,
	loam::{self, Call, Invocation, ReferenceRequest},
};
use rooms_application::{
	content::session::{
		custody::{self, Coordinate, Outcome},
		outgoing::{FileSource, Origin, Update},
		uploads, workspace,
	},
	fields::{List, Text},
	room::{
		attachment::Attachment,
		carries::Carried,
		line::{Posted, Standing},
		message::ChangeKind,
	},
};
use rooms_glowcap::client::{Deadline, Tasks};
use std::{num::NonZeroU64, rc::Rc};
mod adoption;
pub(super) use adoption::adopt;

pub(super) struct Edit<'a> {
	pub text: &'a str,
	pub change: ChangeKind,
	pub keep: Option<&'a [u32]>,
	pub submitted: &'a [Attachment<Ref>],
}

pub(super) struct Post<'a> {
	/// The number the line is kept under, from `next_id`.
	pub id: rooms_application::session::state::SafeInteger,
	pub operation: &'a str,
	pub conversation: &'a str,
	pub text: &'a str,
	pub carried: Carried,
	pub files: &'a [Attachment<Ref>],
}

/// One admitted worker owns the original source, scalar provenance, caption
/// fixed archive identity (64 bytes for an introduced direct) and the actual
/// selected recording writer
/// and at most eight attachment edges through its observed effect and private
/// settlement. Borrowing invocation arguments cannot survive either wait.
/// Re-reading current intent would change sender identity or file selection.
/// The existing eight-worker limit bounds these copies. File bytes remain at
/// their source or in the session's pool of direct files. Neither capture nor
/// its persisted plan materializes them.
pub(super) struct Capture<P: Tasks> {
	update: Update,
	event: Option<super::activity::PreparedEvent<P>>,
	confirmed: bool,
	text: String,
	change: ChangeKind,
	destination: Option<crate::archive::session::Destination>,
	history: workspace::Id,
	post: bool,
	upload: bool,
}
fn restore(location: records::Location) -> Result<ReferenceRequest> {
	Ok(ReferenceRequest::RestorePage {
		page: location
			.page
			.checked_sub(1)
			.ok_or_else(|| loam::refusal("invalid outgoing custody page"))?,
		field: location.field,
	})
}
pub(super) fn references(
	input: Invocation<'_>,
	record: &records::Reading,
	target: Coordinate,
) -> Result<Vec<ReferenceRequest>> {
	if target.role != custody::Role::Line {
		return Ok(Vec::new());
	}
	let provenance = records::provenance(input)?;
	let Some(origin) = provenance
		.outgoing
		.as_slice()
		.iter()
		.find(|origin| Coordinate::new(custody::Role::Line, origin.line) == target)
	else {
		return Ok(Vec::new());
	};
	std::iter::once(Coordinate::new(custody::Role::SessionAccess, origin.source))
		.chain(
			origin
				.files
				.as_slice()
				.iter()
				.map(|file| Coordinate::new(custody::Role::SourceBlob, file.source)),
		)
		.map(|key| {
			restore(records::location(
				&record
					.custody
					.get(key)
					.ok_or_else(|| loam::refusal("outgoing source custody is absent"))?,
			))
		})
		.collect()
}
/// The number the next line this session sends is kept under: past every
/// number the session, the workspace's custody, and its recorded lines hold.
/// Nothing is reserved until a post takes it, so asking twice gives one answer.
pub(super) fn next_id<P: Tasks + Deadline + Clone + 'static>(
	owner: &State<P>,
	record: &records::Record,
) -> Result<rooms_application::session::state::SafeInteger> {
	let existing = record
		.intent
		.conversations
		.as_slice()
		.iter()
		.flat_map(|row| row.lines())
		.map(|row| row.id.get())
		.max()
		.unwrap_or(0);
	if record.custody.next_identity().get() == 0 {
		return Err(loam::refusal("line identities exhausted"));
	}
	let id = owner.next_line.get().max(record.custody.next_identity().get()).max(
		existing
			.checked_add(1)
			.ok_or_else(|| loam::refusal("line identities exhausted"))?,
	);
	rooms_application::session::state::SafeInteger::new(id)
		.filter(|id| rooms_application::room::message::LineId::new(id.get()).is_some())
		.ok_or_else(|| loam::refusal("line identities exhausted"))
}
impl<P: Tasks + Deadline + Clone + 'static> Capture<P> {
	pub(super) fn post(
		owner: &Rc<State<P>>,
		record: &mut records::Record,
		input: Invocation<'_>,
		call: &Call<'_>,
		source: Ref,
		post: Post<'_>,
	) -> Result<Self> {
		let Post {
			id,
			operation,
			conversation,
			text,
			carried: Carried {
				previews,
				links,
				place,
				act,
				..
			},
			files,
		} = post;
		let direct = record
			.intent
			.conversations
			.as_slice()
			.iter()
			.find_map(|row| match row {
				workspace::Conversation::Direct(row) if row.id.text().as_str() == Some(conversation) => Some(row),
				_ => None,
			})
			.ok_or_else(|| loam::refusal("outgoing direct conversation is absent"))?;
		let history = direct.history_id();
		let directory = record
			.intent
			.directories
			.as_slice()
			.iter()
			.find(|row| row.id == direct.directory)
			.ok_or_else(|| loam::refusal("outgoing directory is absent"))?;
		if record.outgoing.as_slice().len() == custody::MAX_FIELDS_PER_ROLE
			|| direct.lines.as_slice().len() == custody::MAX_FIELDS_PER_ROLE
		{
			return Err(loam::refusal("outgoing line custody is full"));
		}
		let from = directory
			.assigned_nick
			.as_ref()
			.unwrap_or(&directory.nick)
			.text()
			.as_str()
			.filter(|from| rooms_application::room::inbox::valid_nick(from))
			.ok_or_else(|| loam::refusal("outgoing nickname is unavailable"))?;
		let generation = NonZeroU64::new(id.get()).ok_or_else(|| loam::refusal("invalid outgoing line identity"))?;
		let mut allocated = allocation::Allocator::new(record, generation);
		let key = allocated.allocate(custody::Role::Line)?;
		let source_key = allocated.allocate(custody::Role::SessionAccess)?;
		let file_keys = (0..files.len())
			.map(|_| allocated.allocate(custody::Role::SourceBlob))
			.collect::<Result<Vec<_>>>()?;
		let mut grants = [[0; 33]; 65];
		if call.accounting_path(&mut grants)? == 0 {
			return Err(loam::refusal("original posting grant is absent"));
		}
		let posting = Some(rooms_application::content::session::outgoing::Posting::new(
			direct.inbox,
			grants[0],
		));
		let origin = Origin {
			posting,
			line: key,
			route: direct
				.access
				.ok_or_else(|| loam::refusal("original direct route is absent"))?,
			source: source_key,
			id,
			generation: Text::new(format!("{}:sent", owner.activity.incarnation_hex()?).into())
				.ok_or_else(|| loam::refusal("outgoing live identity is not admitted"))?,
			directory: direct.directory.clone(),
			conversation: direct.id.clone(),
			from: Text::new(from.into()).ok_or_else(|| loam::refusal("outgoing nickname is unavailable"))?,
			previews,
			standing: Standing::posted(Posted::of(!links.is_empty(), text), files.len()),
			links,
			in_session: place == rooms_application::room::place::Place::DirectSession,
			act,
			files: List::new(
				files
					.iter()
					.enumerate()
					.map(|(index, file)| rooms_application::content::session::outgoing::File {
						description: uploads::Description::from_file(&file.description),
						source: file_keys[index],
					})
					.collect(),
			)
			.ok_or_else(|| loam::refusal("outgoing file selection exceeds its bound"))?,
		};
		owner.next_line.set(id.get() + 1);
		record.custody.set_next_identity(
			rooms_application::fields::SafeInteger::new(id.get() + 1)
				.unwrap_or(rooms_application::fields::SafeInteger::ZERO),
		);
		let event = owner.activity.prepare_outgoing(
			source,
			&origin,
			text,
			ChangeKind::Said,
			files.to_vec(),
			Some(operation),
		)?;
		Ok(Self {
			update: Update {
				origin,
				existing: false,
				files: List::new((0..files.len()).map(FileSource::Submitted).collect())
					.ok_or_else(|| loam::refusal("outgoing file selection exceeds its bound"))?,
			},
			event: Some(event),
			confirmed: false,
			text: text.into(),
			change: ChangeKind::Said,
			destination: super::content::recording::destination(owner, &records::metadata(input)?)?,
			history,
			post: true,
			upload: false,
		})
	}
	pub(super) fn change(
		owner: &Rc<State<P>>,
		record: &mut records::Record,
		call: &mut Call<'_>,
		input: Invocation<'_>,
		target: Coordinate,
		edit: Edit<'_>,
	) -> Result<Option<Self>> {
		let Edit {
			text,
			change,
			keep,
			submitted,
		} = edit;
		let Some(mut origin) = record
			.outgoing
			.as_slice()
			.iter()
			.find(|origin| Coordinate::new(custody::Role::Line, origin.line) == target)
			.cloned()
		else {
			return Ok(None);
		};
		let history = record
			.intent
			.conversations
			.as_slice()
			.iter()
			.find(|row| row.id() == &origin.conversation)
			.ok_or_else(|| loam::refusal("original outgoing conversation is absent"))?
			.history_id();
		if record.effects.as_slice().iter().any(|effect| {
			matches!(effect.outcome, Outcome::Unresolved)
				&& effect
					.outgoing
					.as_ref()
					.is_some_and(|update| update.existing && update.origin.line == origin.line)
		}) {
			return Err(loam::refusal("original outgoing line has a pending change"));
		}
		let generation = NonZeroU64::new(record.custody.next_identity().get())
			.ok_or_else(|| loam::refusal("sender identities exhausted"))?;
		record.custody.set_next_identity(
			rooms_application::fields::SafeInteger::new(generation.get() + 1)
				.unwrap_or(rooms_application::fields::SafeInteger::ZERO),
		);
		let mut allocated = allocation::Allocator::new(record, generation);
		let source = record
			.custody
			.session_access(origin.source)
			.ok_or_else(|| loam::refusal("original outgoing source is absent"))?
			.reference
			.resolve(call, input)?;
		let mut files = Vec::new();
		let mut selected = Vec::new();
		let mut metadata = Vec::new();
		let kept: Vec<usize> = if change == ChangeKind::Withdrawn {
			Vec::new()
		} else {
			keep.map_or_else(
				|| (0..origin.files.as_slice().len()).collect(),
				|keep| keep.iter().map(|index| *index as usize).collect(),
			)
		};
		for at in kept {
			let file = origin
				.files
				.as_slice()
				.get(at)
				.ok_or_else(|| loam::refusal("outgoing kept file is absent"))?;
			let blob = record
				.custody
				.source_blob(file.source)
				.ok_or_else(|| loam::refusal("outgoing file source is absent"))?
				.reference
				.resolve(call, input)?;
			files.push(Attachment {
				description: file.description.file().map_err(|e| loam::refusal(e.to_string()))?,
				blob,
			});
			metadata.push(file.clone());
			selected.push(FileSource::Retained(file.source));
		}
		for (index, file) in submitted.iter().enumerate() {
			files.push(file.clone());
			metadata.push(rooms_application::content::session::outgoing::File {
				description: uploads::Description::from_file(&file.description),
				source: allocated.allocate(custody::Role::SourceBlob)?,
			});
			selected.push(FileSource::Submitted(index));
		}
		origin.files = List::new(metadata).ok_or_else(|| loam::refusal("outgoing file selection exceeds its bound"))?;
		// An act is said once, so no change keeps it.
		origin.act = None;
		Carried {
			previews: origin.previews,
			links: origin.links,
			..
		} = Carried::changed_from(&origin.previews, &origin.links, change, text);
		// The first words of a line posted without any are recorded as said,
		// as the room announces them.
		let change = origin.standing.announced(change, text);
		if change != ChangeKind::Withdrawn {
			origin.standing = origin.standing.after(change, text, files.len());
		}
		let event = owner
			.activity
			.prepare_outgoing(source, &origin, text, change, files, None)?;
		Ok(Some(Self {
			update: Update {
				origin,
				existing: true,
				files: List::new(selected).ok_or_else(|| loam::refusal("outgoing file selection exceeds its bound"))?,
			},
			event: Some(event),
			confirmed: false,
			text: text.into(),
			change,
			destination: super::content::recording::destination(owner, &records::metadata(input)?)?,
			history,
			post: false,
			upload: false,
		}))
	}
	pub(super) fn upload(mut self) -> Self {
		self.upload = true;
		self
	}
	/// Whether the capture records an edit of a line that is already posted.
	pub(super) fn is_edit(&self) -> bool {
		!self.post && matches!(self.change, ChangeKind::Said | ChangeKind::Edited)
	}
	pub(super) fn reservation(&self) -> Update {
		self.update.clone()
	}
	/// Loam admission reserves presentation bytes. Its committed worker creates
	/// the file actors outside the content callback, before any remote dispatch.
	pub(super) fn prepare(&mut self) -> Result<()> {
		let event = self
			.event
			.as_mut()
			.ok_or_else(|| loam::refusal("outgoing event is already committed"))?;
		event.prepare_files()
	}
	/// Serve the sender's own view of each submitted file from the session's
	/// copy, matched by the file's place in the message. The stored line still
	/// names the client's reference. Call this before `prepare`, while no file
	/// actor shares the event.
	pub(super) fn serve_copies(&mut self, upload: &super::uploads::Pipeline) -> Result<()> {
		let event = self
			.event
			.as_mut()
			.ok_or_else(|| loam::refusal("outgoing event is already committed"))?;
		let event = Rc::get_mut(&mut event.event).ok_or_else(|| loam::refusal("outgoing event is already prepared"))?;
		for (file, selected) in event.files.iter_mut().zip(self.update.files.as_slice()) {
			if let FileSource::Submitted(index) = selected
				&& let Some(root) = upload.copy_root(*index)
			{
				file.blob = root.clone();
			}
		}
		Ok(())
	}
	pub(super) fn complete(&mut self, owner: &Rc<State<P>>, outcome: &mut Settlement) -> Result<Argument> {
		// Only a sent line has an occurrence to record.
		if !outcome.is_result() {
			return Ok(Argument::Void);
		}
		let Argument::List(parts) = &mut outcome.0 else {
			return Ok(Argument::Void);
		};
		let [data, fields] = parts.as_mut_slice() else {
			return Err(loam::refusal("invalid outgoing settlement"));
		};
		let event = self
			.event
			.as_ref()
			.ok_or_else(|| loam::refusal("outgoing event is already committed"))?;
		let history = owner.recording.borrow().as_ref().and_then(|sink| {
			sink.outgoing(
				event.event.origin.source(),
				super::recording::Outgoing {
					origin: &self.update.origin,
					history: &self.history,
					text: &self.text,
					change: self.change,
				},
				&event.event.files,
				self.destination.clone(),
			)
		});
		event.record(history.clone());
		if self.post && self.upload {
			let mut result: uploads::Outcome = serde_json::from_str(
				data.as_str()
					.ok_or_else(|| loam::refusal("outgoing upload data required"))?,
			)
			.map_err(|_| loam::refusal("invalid outgoing upload result"))?;
			result.id = Some(self.update.origin.id);
			result.history = history.and_then(rooms_application::content::session::results::History::from_coordinates);
			*data = serde_json::to_string(&result)
				.map_err(|_| loam::refusal("invalid outgoing upload result"))?
				.into();
			if fields.as_list().is_some_and(|fields| fields.is_empty()) {
				self.event.take();
				return Ok(Argument::Void);
			}
		} else if self.post {
			let mut result: rooms_application::content::session::results::PostedLine = serde_json::from_str(
				data.as_str()
					.ok_or_else(|| loam::refusal("outgoing result data required"))?,
			)
			.map_err(|_| loam::refusal("invalid outgoing line result"))?;
			result.id = Some(self.update.origin.id);
			result.history = history.and_then(rooms_application::content::session::results::History::from_coordinates);
			*data = serde_json::to_string(&result)
				.map_err(|_| loam::refusal("invalid outgoing line result"))?
				.into();
			if fields.as_list().is_some_and(|fields| fields.is_empty()) {
				self.event.take();
				return Ok(Argument::Void);
			}
		}
		self.confirmed = true;
		serde_json::to_string(&self.update)
			.map(Argument::String)
			.map_err(|_| loam::refusal("invalid outgoing provenance"))
	}
	/// Private settlement has committed line custody before a viewer accepts
	/// the occurrence. Taking the reservation publishes it only once.
	pub(super) fn publish(&mut self) {
		if self.confirmed
			&& let Some(event) = self.event.take()
		{
			event.publish();
		}
	}
}
