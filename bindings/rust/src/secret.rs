//! Secret bytes this binding holds only long enough to hand to the library.

use core::ops::{Deref, DerefMut};

/// Bytes overwritten with zeros when dropped. Keep the value where it was
/// made: a move copies the bytes and leaves the first copy as it was.
pub(crate) struct Wiped<const N: usize>(pub(crate) [u8; N]);

impl<const N: usize> Deref for Wiped<N> {
	type Target = [u8; N];

	fn deref(&self) -> &[u8; N] {
		&self.0
	}
}

impl<const N: usize> DerefMut for Wiped<N> {
	fn deref_mut(&mut self) -> &mut [u8; N] {
		&mut self.0
	}
}

impl<const N: usize> Drop for Wiped<N> {
	fn drop(&mut self) {
		self.0.fill(0);
		// The bytes are never read again, so say they are observed here or
		// the compiler may drop the write.
		core::hint::black_box(&mut self.0);
	}
}
