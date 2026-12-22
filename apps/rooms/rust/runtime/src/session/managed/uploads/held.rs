//! Direct files this session holds in memory for the people it sent them to.
//! A client that sends through a session access may leave when its send
//! settles, so the session copies each of its files once and serves the copy
//! until the session ends or newer files need the room. Nothing is stored.
//! A copy belongs to the line it was sent with: pausing or revoking the access
//! that sent it takes neither back from the person who received them.
use glowcap::{Host, Ref, Result};
use rooms_application::files::{FileDescription, sources as policy};
use rooms_glowcap::client::{
	self, Deadline, Tasks,
	sources::{Reader, Source, Sources},
};
use std::{
	any::Any,
	cell::{Cell, RefCell},
	collections::VecDeque,
	future::{Future, ready},
	pin::Pin,
	rc::Rc,
};

/// One file's bytes, appended by the upload that copies them and read by
/// offset afterwards.
pub(in crate::session::managed) type Bytes = Rc<RefCell<Vec<u8>>>;
struct Stored(Bytes);
impl Reader for Stored {
	fn read(
		&self,
		offset: usize,
		length: usize,
	) -> Pin<Box<dyn Future<Output = core::result::Result<Vec<u8>, String>>>> {
		let bytes = self.0.borrow();
		let span = offset
			.checked_add(length)
			.and_then(|end| bytes.get(offset..end))
			.map(<[u8]>::to_vec)
			.ok_or_else(|| policy::Error::Source.to_string());
		Box::pin(ready(span))
	}
}
/// Room for one message's files, taken before any byte is read. Dropping it
/// gives the room back and expires the capabilities.
pub(in crate::session::managed) struct Reservation {
	pub files: Vec<(Ref, Bytes)>,
	lease: Box<dyn Any>,
	_copying: Copying,
}
/// What the messages still being copied take from the pool. No kept message
/// can make room for them.
#[derive(Clone, Copy, Default)]
struct Charge {
	files: usize,
	bytes: usize,
}
struct Copying {
	total: Rc<Cell<Charge>>,
	charge: Charge,
}
impl Drop for Copying {
	fn drop(&mut self) {
		let total = self.total.get();
		self.total.set(Charge {
			files: total.files - self.charge.files,
			bytes: total.bytes - self.charge.bytes,
		});
	}
}
/// The session's one pool of held direct files, under the same file, byte and
/// read limits a sending client's pool has.
pub(in crate::session::managed) struct Held<P: Tasks> {
	sources: Sources<P>,
	/// Kept messages, oldest first. Each entry is a lease whose drop expires
	/// its files.
	kept: RefCell<VecDeque<Box<dyn Any>>>,
	copying: Rc<Cell<Charge>>,
}
impl<P: Deadline + Tasks + Clone + 'static> Held<P> {
	pub fn new(platform: P) -> Self {
		Self {
			sources: Sources::new(platform),
			kept: RefCell::new(VecDeque::new()),
			copying: Rc::default(),
		}
	}
	/// Reserve room for `files`, dropping the oldest kept messages while the
	/// pool is full. A message being copied is never dropped for another, so
	/// a request those messages leave no room for is refused with every kept
	/// message intact.
	pub fn reserve(&self, host: &Host, files: &[FileDescription]) -> Result<Reservation> {
		let charge = Charge {
			files: files.iter().filter(|file| file.size() > 0).count(),
			bytes: files.iter().map(FileDescription::size).sum(),
		};
		let copying = self.copying.get();
		if copying.files + charge.files > policy::MAX_SOURCES
			|| copying.bytes.saturating_add(charge.bytes) > policy::MAX_BYTES
		{
			return Err(super::refuse(&policy::Error::Capacity.to_string()));
		}
		let copies = files.iter().map(|_| Bytes::default()).collect::<Vec<_>>();
		loop {
			let sources = files
				.iter()
				.zip(&copies)
				.map(|(file, bytes)| Source::reader(file.clone(), Stored(bytes.clone())))
				.collect();
			match self.sources.hold_local(host, sources) {
				Ok(lent) => {
					for (file, bytes) in files.iter().zip(&copies) {
						bytes.borrow_mut().reserve_exact(file.size());
					}
					self.copying.set(Charge {
						files: copying.files + charge.files,
						bytes: copying.bytes + charge.bytes,
					});
					return Ok(Reservation {
						files: lent.roots().iter().cloned().zip(copies).collect(),
						lease: Box::new(lent),
						_copying: Copying {
							total: self.copying.clone(),
							charge,
						},
					});
				}
				Err(client::Error::Sources(policy::Error::Capacity))
					if self.kept.borrow_mut().pop_front().is_some() => {}
				Err(error) => return Err(super::refuse(&error.to_string())),
			}
		}
	}
	/// Keep a copied message's files readable from here on.
	pub fn keep(&self, reservation: Reservation) {
		self.kept.borrow_mut().push_back(reservation.lease);
	}
}
