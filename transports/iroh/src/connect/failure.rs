//! A failed dial carries a classification and an optional, bounded UTF-8 diagnostic.

use crate::{DIAL_TEXT_BYTES, caller_out};

/// The bounded text of one failed dial: iroh's own account of the fault,
/// kept beside the code that classifies it. A descriptive failure allocates
/// one fixed-size block rather than growing a `String`. Code-only failures
/// allocate nothing. Text past the bound is dropped at the last whole UTF-8
/// sequence that fits, and a caller's copy into a smaller buffer truncates the
/// same way, so a consumer may treat the bytes as a string on either side.
struct DialText {
	len: usize,
	bytes: [u8; DIAL_TEXT_BYTES],
}

impl DialText {
	const EMPTY: DialText = DialText {
		len: 0,
		bytes: [0; DIAL_TEXT_BYTES],
	};

	/// Render `args` into fresh bounded storage.
	fn describe(args: std::fmt::Arguments<'_>) -> DialText {
		let mut text = DialText::EMPTY;
		// A full buffer stops formatting. Keep the prefix already written.
		let _ = std::fmt::Write::write_fmt(&mut text, args);
		text
	}

	fn as_str(&self) -> &str {
		// Every byte arrived through `write_str` at a char boundary.
		std::str::from_utf8(&self.bytes[..self.len]).unwrap_or("")
	}
}

impl std::fmt::Write for DialText {
	fn write_str(&mut self, s: &str) -> std::fmt::Result {
		let room = DIAL_TEXT_BYTES - self.len;
		let take = s.floor_char_boundary(room);
		self.bytes[self.len..self.len + take].copy_from_slice(&s.as_bytes()[..take]);
		self.len += take;
		if take < s.len() {
			// A later, shorter fragment must not fill a gap left by a split character.
			return Err(std::fmt::Error);
		}
		Ok(())
	}
}

/// Why one dial failed: the classification every caller branches on, and the
/// text only a diagnostic reads. It lives in the endpoint's dial table from
/// completion until `finish_connect` removes the row, and dies with it. The
/// blocking dial never stores one, handing the text straight to its caller.
pub(crate) struct DialFailure {
	pub(super) code: i32,
	// Most classifications need no prose. Keep the comparatively large bounded
	// diagnostic off the async state machine and allocate it only for failures
	// that have transport detail to retain.
	text: Option<Box<DialText>>,
}

impl DialFailure {
	pub(super) fn code_only(code: i32) -> DialFailure {
		DialFailure { code, text: None }
	}

	pub(super) fn described(code: i32, args: std::fmt::Arguments<'_>) -> DialFailure {
		DialFailure {
			code,
			text: Some(Box::new(DialText::describe(args))),
		}
	}
}

impl From<i32> for DialFailure {
	fn from(code: i32) -> DialFailure {
		DialFailure::code_only(code)
	}
}

/// Publish one failed dial's text through the caller's optional buffer. The
/// copied byte count lands in `out_text_len`: zero on success, for a pending
/// request, or when the caller passed no buffer.
///
/// # Safety
/// The caller owns both outputs. Each is null or writable for the duration
/// of the call, for `out_cap` bytes and one `usize` respectively.
pub(super) unsafe fn report_text(failure: Option<&DialFailure>, out: *mut u8, out_cap: usize, out_len: *mut usize) {
	let text = failure.and_then(|f| f.text.as_deref()).map_or("", DialText::as_str);
	let fits = text.floor_char_boundary(out_cap);
	// SAFETY: the caller provides out_cap writable bytes or null. Borrow only the prefix we can fill.
	let copied = match unsafe { caller_out(out, fits) } {
		Some(slots) => {
			slots.write_copy_of_slice(&text.as_bytes()[..fits]);
			fits
		}
		None => 0,
	};
	// SAFETY: out_len is null or one writable usize.
	if let Some(slot) = unsafe { out_len.as_mut() } {
		*slot = copied;
	}
}

#[cfg(test)]
mod tests {
	use super::*;

	#[test]
	fn truncation_stops_at_the_first_fragment_that_does_not_fit() {
		let head = "a".repeat(DIAL_TEXT_BYTES - 1);
		let tail = "€";
		let text = DialText::describe(format_args!("{head}{tail}!"));
		assert_eq!(text.as_str(), head);
	}

	/// The retained text is bounded at `DIAL_TEXT_BYTES` and never splits a UTF-8
	/// sequence, on the way in and on the way out to a shorter caller buffer.
	#[test]
	fn dial_text_truncates_at_a_char_boundary() {
		// A three-byte character never divides the bound evenly, so the cut lands
		// inside one and the whole character has to go.
		let long = "€".repeat(DIAL_TEXT_BYTES);
		let failure = DialFailure::described(1, format_args!("{long}"));
		let text = failure.text.as_ref().unwrap();
		assert_eq!(text.as_str().len(), DIAL_TEXT_BYTES - DIAL_TEXT_BYTES % 3);
		assert!(text.as_str().chars().all(|c| c == '€'));

		let mut out = [0u8; 4];
		let mut len = usize::MAX;
		// SAFETY: every buffer below is null or live for the given extent.
		unsafe { report_text(Some(&failure), out.as_mut_ptr(), out.len(), &mut len) };
		assert_eq!(len, 3, "a copy stops at the last whole character that fits");
		assert_eq!(&out[..3], "€".as_bytes());

		// SAFETY: every buffer below is null or live for the given extent.
		unsafe { report_text(Some(&failure), std::ptr::null_mut(), 0, &mut len) };
		assert_eq!(len, 0, "a null buffer declines the text");
	}

	/// A copy reports what it wrote for a fitting buffer, a too-small buffer, and
	/// a null buffer at any capacity, and never writes past the reported count.
	#[test]
	fn dial_text_copy_answers_each_buffer_shape() {
		let failure = DialFailure::described(1, format_args!("refused"));
		// Each call starts from a count no copy reports, so a call that reported
		// nothing fails its assertion.
		let copied = |out: *mut u8, cap: usize| {
			let mut len = usize::MAX;
			// SAFETY: every buffer below is null or live for the given extent.
			unsafe { report_text(Some(&failure), out, cap, &mut len) };
			len
		};

		let mut roomy = [0xAAu8; 9];
		assert_eq!(copied(roomy.as_mut_ptr(), roomy.len()), 7);
		assert_eq!(&roomy[..7], b"refused");
		assert_eq!(&roomy[7..], [0xAA; 2], "bytes past the text stay untouched");

		let mut exact = [0xAAu8; 7];
		assert_eq!(copied(exact.as_mut_ptr(), exact.len()), 7);
		assert_eq!(&exact, b"refused");

		let mut small = [0xAAu8; 3];
		assert_eq!(copied(small.as_mut_ptr(), small.len()), 3);
		assert_eq!(&small, b"ref");

		let mut untouched = [0xAAu8; 2];
		assert_eq!(copied(untouched.as_mut_ptr(), 0), 0, "zero capacity copies nothing");
		assert_eq!(untouched, [0xAA; 2]);

		assert_eq!(copied(std::ptr::null_mut(), 0), 0);
		assert_eq!(
			copied(std::ptr::null_mut(), 16),
			0,
			"a null buffer declines the text at any capacity"
		);
		// SAFETY: every buffer below is null or live for the given extent.
		unsafe { report_text(Some(&failure), std::ptr::null_mut(), 16, std::ptr::null_mut()) };
	}
}
