//! Reading a harness's stdout one line at a time, within the runner's bound.
//! A line past [`MAX_LINE_BYTES`] is not held: its bytes go through a
//! [`Scanner`] as they are discarded, and the line is reported with the
//! scalar members its top-level object held.
use super::MAX_LINE_BYTES;
use crate::bot::harness::{Scanner, Skipped};
use tokio::io::{AsyncBufRead, AsyncBufReadExt};

/// The note for a line longer than the runner reads.
pub(super) const LONG_LINE: &str = "the harness wrote a line longer than the runner reads, and it was skipped";

/// What the next read found.
#[derive(Debug, PartialEq, Eq)]
pub(super) enum Read {
	Line(String),
	/// A line too long to read, with what its top level held.
	Skipped(Skipped),
	End,
}

/// Where reading stdout stands between lines. Bytes accumulate in `line`, so
/// dropping a read between calls loses nothing. `scanner` reads the rest of
/// an oversized line while it is discarded, and `skipped` counts those lines.
#[derive(Default)]
pub(super) struct Lines {
	line: Vec<u8>,
	scanner: Option<Scanner>,
	skipped: usize,
}

impl Lines {
	fn take(&mut self) -> String {
		String::from_utf8_lossy(&std::mem::take(&mut self.line)).into_owned()
	}

	/// Whether a line was too long to read, including one cut off by the end
	/// of the output.
	pub(super) fn skipped_any(&self) -> bool {
		self.skipped > 0 || self.scanner.is_some()
	}

	pub(super) async fn next<R: AsyncBufRead + Unpin>(&mut self, reader: &mut R) -> std::io::Result<Read> {
		loop {
			let available = reader.fill_buf().await?;
			if available.is_empty() {
				if self.line.is_empty() {
					return Ok(Read::End);
				}
				return Ok(Read::Line(self.take()));
			}
			let end = available.iter().position(|byte| *byte == b'\n');
			let count = end.map_or(available.len(), |at| at + 1);
			let chunk = &available[..count - usize::from(end.is_some())];
			if let Some(scanner) = &mut self.scanner {
				scanner.feed(chunk);
			} else if self.line.len() + count > MAX_LINE_BYTES {
				let mut scanner = Scanner::default();
				scanner.feed(&std::mem::take(&mut self.line));
				scanner.feed(chunk);
				self.scanner = Some(scanner);
			} else {
				self.line.extend_from_slice(chunk);
			}
			reader.consume(count);
			if end.is_some() {
				if let Some(scanner) = self.scanner.take() {
					self.skipped += 1;
					return Ok(Read::Skipped(scanner.finish()));
				}
				return Ok(Read::Line(self.take()));
			}
		}
	}
}

#[cfg(test)]
mod tests {
	use super::*;
	use tokio::io::BufReader;

	#[tokio::test]
	async fn a_line_past_the_bound_is_reported_with_its_members() {
		let mut output = br#"{"id":7,"method":"m","params":""#.to_vec();
		output.resize(output.len() + MAX_LINE_BYTES, b'x');
		output.extend_from_slice(b"\"}\nnext\n");
		let mut reader = BufReader::new(output.as_slice());
		let mut lines = Lines::default();
		let Read::Skipped(skipped) = lines.next(&mut reader).await.unwrap() else {
			panic!("the long line is skipped");
		};
		assert_eq!(skipped.member("id"), Some("7"));
		assert_eq!(skipped.member("method"), Some("\"m\""));
		assert_eq!(lines.next(&mut reader).await.unwrap(), Read::Line("next".into()));
		assert_eq!(lines.next(&mut reader).await.unwrap(), Read::End);
		assert!(lines.skipped_any());
	}
}
