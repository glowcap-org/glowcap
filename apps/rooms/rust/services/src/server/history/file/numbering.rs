//! The exclusive history writer commits a reservation before publishing lines.
use super::{Directory, Error, atomic, refuse};
use rooms_application::{room::message::LineId, server::rooms::LineNumbers};
use std::{
	fs::File,
	io::{self, Read},
};

pub(super) const FILE: &str = "line-numbers";
/// Each room can publish four billion lines in one server run. Reserving once keeps a synchronous
/// write off the posting path and leaves over two million restarts in the
/// browser-safe integer space.
const PER_START: u64 = 1 << 32;
const FILE_BYTES: u64 = 32;

pub(super) fn reserve(directory: &Directory, had_files: bool, observed: u64) -> Result<LineNumbers, Error> {
	let first = match File::open(directory.path().join(FILE)) {
		Ok(file) => {
			let mut text = String::new();
			file.take(FILE_BYTES + 1).read_to_string(&mut text)?;
			if text.len() as u64 > FILE_BYTES {
				return Err(refuse("room history has an oversized line-number reservation"));
			}
			text.strip_suffix('\n')
				.and_then(|value| value.parse::<u64>().ok())
				.ok_or_else(|| refuse("room history has an invalid line-number reservation"))?
		}
		Err(error) if error.kind() == io::ErrorKind::NotFound && !had_files => 1,
		Err(error) if error.kind() == io::ErrorKind::NotFound => {
			return Err(refuse(
				"room history is missing its line-number reservation. Restore the complete backup, or stop the server and move history aside when upgrading from a version without durable line numbers",
			));
		}
		Err(error) => return Err(error.into()),
	};
	if first <= observed || first > LineId::MAX {
		return Err(refuse("room history has no unused line-number reservation"));
	}
	let next = (first + PER_START).min(LineId::MAX + 1);
	let range = LineNumbers::new(first..next).ok_or_else(|| refuse("room history has an invalid reservation"))?;
	let encoded = format!("{next}\n");
	atomic::replace(directory, FILE, std::iter::once(encoded.as_bytes()))?;
	Ok(range)
}
