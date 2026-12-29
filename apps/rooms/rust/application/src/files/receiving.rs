//! Receiver custody shares the direct-file ceilings, independently of sender
//! custody. A completed materialization remains charged until its final lease.
use super::sources::{MAX_BYTES, MAX_READS, MAX_SOURCES};
use alloc::rc::Rc;
use core::cell::Cell;
#[derive(Clone, Copy, Default, Debug, PartialEq, Eq)]
pub struct Usage {
	pub files: usize,
	pub bytes: usize,
	pub active: usize,
}
#[derive(Default)]
pub struct Budget(Rc<Cell<Usage>>);
pub struct Charge {
	usage: Rc<Cell<Usage>>,
	bytes: usize,
	active: bool,
}
impl Budget {
	pub fn usage(&self) -> Usage {
		self.0.get()
	}
	pub fn reserve(&self, bytes: usize) -> Option<Charge> {
		let mut usage = self.usage();
		if usage.active >= MAX_READS || usage.files >= MAX_SOURCES || bytes > MAX_BYTES.saturating_sub(usage.bytes) {
			return None;
		}
		usage.files += 1;
		usage.bytes += bytes;
		usage.active += 1;
		self.0.set(usage);
		Some(Charge {
			usage: self.0.clone(),
			bytes,
			active: true,
		})
	}
}
impl Charge {
	pub fn captured(&mut self) {
		if self.active {
			let mut usage = self.usage.get();
			usage.active -= 1;
			self.usage.set(usage);
			self.active = false;
		}
	}
}
impl Drop for Charge {
	fn drop(&mut self) {
		self.captured();
		let mut usage = self.usage.get();
		usage.files -= 1;
		usage.bytes -= self.bytes;
		self.usage.set(usage);
	}
}

/// The type a received file's bytes are given when the browser holds them.
///
/// A shown file lives at a `blob:` URL in the page's origin, and a reader can
/// open any shown image in its own tab. An SVG opened that way is a document,
/// and a document carries script. Among the types the viewer shows or plays,
/// the XML ones are the documents, so those are held as plain bytes along
/// with everything a reader can only save; the rest keep the type an `<img>`
/// or `<video>` needs. The sender chose the type, so it is read as the
/// browser would: case-insensitive, with parameters such as a charset
/// ignored. The page's `media.ts` makes the same decision for bytes it holds
/// itself.
pub fn blob_type(mime: &str) -> &str {
	// Byte slices, because a sender's type may hold a multibyte character
	// where a str slice would have to land on a boundary.
	let essence = mime.split(';').next().unwrap_or("").trim().as_bytes();
	let starts = |prefix: &[u8]| essence.len() >= prefix.len() && essence[..prefix.len()].eq_ignore_ascii_case(prefix);
	let ends = |suffix: &[u8]| {
		essence.len() >= suffix.len() && essence[essence.len() - suffix.len()..].eq_ignore_ascii_case(suffix)
	};
	let shown = starts(b"image/") || starts(b"video/") || starts(b"audio/");
	if shown && !ends(b"+xml") {
		mime
	} else {
		"application/octet-stream"
	}
}

#[cfg(test)]
mod tests {
	use super::blob_type;

	#[test]
	fn a_type_a_browser_would_run_script_from_is_held_as_bytes() {
		for mime in [
			"image/svg+xml",
			"IMAGE/SVG+XML",
			"image/svg+xml; charset=utf-8",
			"text/html",
			"application/xhtml+xml",
			"text/xml",
			"application/xml",
			"image/custom+xml",
			"application/pdf",
			"",
		] {
			assert_eq!(blob_type(mime), "application/octet-stream", "{mime}");
		}
		for mime in ["image/png", "image/webp", "video/mp4", "audio/ogg"] {
			assert_eq!(blob_type(mime), mime);
		}
	}
}
