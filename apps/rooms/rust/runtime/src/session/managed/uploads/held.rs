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
	/// Each file's read capability and its bytes, in the order asked for.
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
/// A kept message, named so the send that kept it can give it up.
pub(in crate::session::managed) type Kept = u64;
struct Message {
	id: Kept,
	/// Every file, empty ones included, which the pool does not count.
	files: usize,
	/// Dropping the lease expires the files.
	_lease: Box<dyn Any>,
}
/// The session's one pool of held direct files, under the same file, byte and
/// read limits a sending client's pool has.
pub(in crate::session::managed) struct Held<P: Tasks> {
	sources: Sources<P>,
	/// Kept messages, oldest first.
	kept: RefCell<VecDeque<Message>>,
	next: Cell<Kept>,
	copying: Rc<Cell<Charge>>,
}
impl<P: Deadline + Tasks + Clone + 'static> Held<P> {
	pub fn new(platform: P) -> Self {
		Self {
			sources: Sources::new(platform),
			kept: RefCell::new(VecDeque::new()),
			next: Cell::new(0),
			copying: Rc::default(),
		}
	}
	/// Reserve room for `files`, dropping the oldest kept messages while the
	/// pool is full. The dropped messages stay dropped if the copy then fails.
	/// A message being copied is never dropped for another, so a request those
	/// messages leave no room for is refused before any kept message is
	/// dropped.
	pub fn reserve(&self, host: &Host, files: &[FileDescription]) -> Result<Reservation> {
		let charge = Charge {
			files: files.iter().filter(|file| file.size() > 0).count(),
			bytes: files.iter().map(FileDescription::size).sum(),
		};
		if charge.bytes > policy::MAX_BYTES {
			return Err(super::refuse(&policy::Error::Bytes.to_string()));
		}
		let copying = self.copying.get();
		if copying.files + charge.files > policy::MAX_SOURCES || copying.bytes + charge.bytes > policy::MAX_BYTES {
			return Err(super::refuse(
				"direct files still being copied leave no room for these, so send them again shortly",
			));
		}
		let mut copies = Vec::with_capacity(files.len());
		for file in files {
			let mut bytes = Vec::new();
			bytes
				.try_reserve_exact(file.size())
				.map_err(|_| super::refuse("the session has no memory for these direct files"))?;
			copies.push(Bytes::new(RefCell::new(bytes)));
		}
		loop {
			let sources = files
				.iter()
				.zip(&copies)
				.map(|(file, bytes)| Source::reader(file.clone(), Stored(bytes.clone())))
				.collect();
			match self.sources.hold_local(host, sources) {
				Ok(lent) => {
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
	/// Keep a copied message's files readable from here on, and drop the oldest
	/// kept messages past the pool's file limit. The pool does not count an
	/// empty file, so this count is what bounds them.
	pub fn keep(&self, reservation: Reservation) -> Kept {
		let id = self.next.get();
		self.next.set(id + 1);
		let mut kept = self.kept.borrow_mut();
		kept.push_back(Message {
			id,
			files: reservation.files.len(),
			_lease: reservation.lease,
		});
		while kept.len() > 1 && kept.iter().map(|message| message.files).sum::<usize>() > policy::MAX_SOURCES {
			kept.pop_front();
		}
		id
	}
	/// Give up a kept message whose line was never sent.
	pub fn forget(&self, id: Kept) {
		self.kept.borrow_mut().retain(|message| message.id != id);
	}
}
#[cfg(test)]
mod tests {
	//! The hold's room is taken, kept, given up, and reclaimed oldest first.
	use super::*;
	use glowcap::{Argument, PendingWork, Runtime, RuntimeConfig, tcp};
	use rooms_application::{protocol_data::READ, room::line::MAX_MESSAGE_FILES};
	use std::time::Duration;

	#[derive(Clone)]
	struct Platform;
	impl Tasks for Platform {
		type Task = rooms_testing::local_set::AbortOnDrop;
		fn spawn(&self, work: impl Future<Output = ()> + 'static) -> Self::Task {
			rooms_testing::local_set::AbortOnDrop::spawn(work)
		}
	}
	impl Deadline for Platform {
		fn monotonic_millis(&self) -> u64 {
			0
		}
		async fn within<T>(&self, ms: u64, work: impl Future<Output = T>) -> Option<T> {
			tokio::time::timeout(Duration::from_millis(ms), work).await.ok()
		}
	}
	fn files(count: usize, size: usize) -> Vec<FileDescription> {
		(0..count)
			.map(|_| FileDescription::parse("file", "application/octet-stream", size as u64, 0, 0).unwrap())
			.collect()
	}
	/// Reserve `count` one-byte files and fill each, as a finished copy has.
	fn copied(held: &Held<Platform>, host: &Host, count: usize) -> Reservation {
		let reservation = held.reserve(host, &files(count, 1)).unwrap();
		for (_, bytes) in &reservation.files {
			bytes.borrow_mut().push(7);
		}
		reservation
	}
	async fn read(host: &Host, root: &Ref) -> Result<Argument> {
		host.send(root, READ, &[Argument::Integer(0), Argument::Integer(1)])
			.await
	}
	async fn scenario(test: impl AsyncFnOnce(&Held<Platform>, &Host)) {
		let runtime = Runtime::open(RuntimeConfig::providers([tcp::provider(tcp::Config::default())]))
			.await
			.unwrap();
		test(&Held::new(Platform), runtime.host()).await;
		runtime.close(PendingWork::Cancel).await.unwrap();
	}
	fn run(test: impl AsyncFnOnce(&Held<Platform>, &Host)) {
		tokio::runtime::Builder::new_current_thread()
			.enable_all()
			.build()
			.unwrap()
			.block_on(rooms_testing::local_set::run_within(
				Duration::from_secs(15),
				scenario(test),
			));
	}

	#[test]
	fn a_kept_message_is_read_until_newer_files_need_its_room() {
		run(async |held, host| {
			let oldest = copied(held, host, MAX_MESSAGE_FILES);
			let root = oldest.files[0].0.clone();
			held.keep(oldest);
			for _ in 1..policy::MAX_SOURCES / MAX_MESSAGE_FILES {
				held.keep(copied(held, host, MAX_MESSAGE_FILES));
			}
			assert!(matches!(read(host, &root).await, Ok(Argument::Bytes(bytes)) if bytes == [7]));
			let newest = copied(held, host, 1);
			let kept = newest.files[0].0.clone();
			held.keep(newest);
			assert!(read(host, &root).await.is_err(), "the oldest message made room");
			assert!(matches!(read(host, &kept).await, Ok(Argument::Bytes(bytes)) if bytes == [7]));
		});
	}
	#[test]
	fn a_message_being_copied_is_not_dropped_for_another() {
		run(async |held, host| {
			let kept = copied(held, host, 1);
			let root = kept.files[0].0.clone();
			held.keep(kept);
			let most = files(3, rooms_application::files::MAX_FILE_BYTES);
			let rest = files(2, rooms_application::files::MAX_FILE_BYTES);
			let copying = held.reserve(host, &most).unwrap();
			let refusal = held.reserve(host, &rest).err().expect("no room beside the copy");
			assert!(refusal.to_string().contains("still being copied"), "{refusal}");
			assert!(read(host, &root).await.is_ok(), "the refusal dropped nothing");
			drop(copying);
			held.reserve(host, &rest).unwrap();
		});
	}
	#[test]
	fn empty_files_are_bounded_by_their_count() {
		run(async |held, host| {
			for _ in 0..2 * policy::MAX_SOURCES / MAX_MESSAGE_FILES {
				held.keep(held.reserve(host, &files(MAX_MESSAGE_FILES, 0)).unwrap());
			}
			let files: usize = held.kept.borrow().iter().map(|message| message.files).sum();
			assert_eq!(files, policy::MAX_SOURCES);
		});
	}
	#[test]
	fn a_forgotten_message_expires() {
		run(async |held, host| {
			let message = copied(held, host, 1);
			let root = message.files[0].0.clone();
			let kept = held.keep(message);
			held.forget(kept);
			assert!(read(host, &root).await.is_err());
		});
	}
}
