//! A settled outgoing line adopts the custody its settlement saved.
use super::*;
use crate::session::managed::records::Field;
use rooms_application::content::session::custody::FieldKey;

/// Settlement copies actual saved edges. A coordinate in the private payload
/// cannot import authority or replace the initiating source of an existing line.
pub(in crate::session::managed) fn adopt(
	record: &mut records::Record,
	id: &rooms_application::session::state::OperationId,
	value: &Argument,
) -> Result<()> {
	if matches!(value, Argument::Void) {
		return Ok(());
	}
	let mut update: Update = serde_json::from_str(
		value
			.as_str()
			.ok_or_else(|| loam::refusal("outgoing provenance required"))?,
	)
	.map_err(|_| loam::refusal("invalid outgoing provenance"))?;
	let receipt = record
		.effects
		.as_slice()
		.iter()
		.find(|receipt| &receipt.operation == id)
		.ok_or_else(|| loam::refusal("outgoing receipt is absent"))?;
	if !receipt
		.outgoing
		.as_ref()
		.is_some_and(|admitted| admitted.matches_completion(&mut update))
	{
		return Err(loam::refusal("original outgoing reservation required"));
	}
	let mut origin = update.origin;
	if update.existing {
		let Some(previous) = record
			.outgoing
			.as_mut_slice()
			.iter_mut()
			.find(|previous| previous.line == origin.line)
		else {
			// Explicit release wins over a late successful effect. Its receipt
			// still settles, without resurrecting the removed local line.
			return Ok(());
		};
		if previous.id != origin.id
			|| previous.generation != origin.generation
			|| previous.source != origin.source
			|| previous.route != origin.route
			|| previous.directory != origin.directory
			|| previous.conversation != origin.conversation
			|| previous.from != origin.from
		{
			return Err(loam::refusal("outgoing origin differs"));
		}
	} else if record
		.outgoing
		.as_slice()
		.iter()
		.any(|other| other.id == origin.id && other.generation == origin.generation)
	{
		return Ok(());
	}
	if !update.existing && !record.intent.conversations.as_slice().iter().any(|row|matches!(row,workspace::Conversation::Direct(row) if row.id==origin.conversation && row.directory==origin.directory && row.access==Some(origin.route))) {return Ok(());}
	let previous_files: Vec<_> = record
		.outgoing
		.as_slice()
		.iter()
		.find(|previous| previous.line == origin.line)
		.into_iter()
		.flat_map(|previous| previous.files.as_slice())
		.map(|file| Coordinate::new(custody::Role::SourceBlob, file.source))
		.collect();
	let Outcome::Committed { retained, .. } = &receipt.outcome else {
		return Ok(());
	};
	let source = receipt.source.reference.clone();
	let submitted: Vec<_> = receipt
		.targets
		.as_slice()
		.iter()
		.filter(|target| target.borrowed().coordinate().role == custody::Role::SourceBlob)
		.map(|target| records::reference(&target.borrowed()).clone())
		.collect();
	let line = retained
		.as_slice()
		.iter()
		.find(|held| held.borrowed().coordinate().role == custody::Role::Line)
		.map(|held| records::reference(&held.borrowed()).clone());
	if !update.existing {
		let Some(line) = line else {
			return Ok(());
		};
		insert(record, custody::Role::Line, origin.line, line)?;
		insert(record, custody::Role::SessionAccess, origin.source, source)?;
	}
	for (file, selected) in origin.files.as_mut_slice().iter_mut().zip(update.files.as_slice()) {
		file.source = match selected {
			FileSource::Retained(key) => *key,
			FileSource::Submitted(index) => {
				insert(
					record,
					custody::Role::SourceBlob,
					file.source,
					submitted
						.get(*index)
						.ok_or_else(|| loam::refusal("submitted outgoing source is absent"))?
						.clone(),
				)?;
				file.source
			}
		};
	}
	if update.files.as_slice().len() != origin.files.as_slice().len() {
		return Err(loam::refusal("outgoing file provenance differs"));
	}
	if update.existing {
		let key = origin.line;
		*record
			.outgoing
			.as_mut_slice()
			.iter_mut()
			.find(|previous| previous.line == key)
			.ok_or_else(|| loam::refusal("original outgoing line is absent"))? = origin;
	} else {
		let direct = record
			.intent
			.conversations
			.as_mut_slice()
			.iter_mut()
			.find_map(|row| match row {
				workspace::Conversation::Direct(row) if row.id == origin.conversation => Some(row),
				_ => None,
			})
			.ok_or_else(|| loam::refusal("original outgoing conversation was removed"))?;
		direct
			.lines
			.try_push(workspace::PostedLine {
				id: origin.id,
				handle: origin.line,
			})
			.map_err(|_| loam::refusal("outgoing displayed line custody is full"))?;
		record
			.outgoing
			.try_push(origin)
			.map_err(|_| loam::refusal("outgoing provenance custody is full"))?;
	}
	rooms_application::content::session::outgoing::release_sources(record, &previous_files);
	Ok(())
}
fn insert<K>(record: &mut records::Record, role: custody::Role, key: FieldKey<K>, reference: Field) -> Result<()> {
	record
		.custody
		.insert(records::restored(Coordinate::new(role, key), reference))
		.map_err(|_| loam::refusal("outgoing custody is full"))?;
	Ok(())
}
