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
type Bytes = Rc<RefCell<Vec<u8>>>;
/// One file being copied into the hold.
pub(in crate::session::managed) struct FileCopy {
	/// The file's place in its message.
	pub index: usize,
	/// The capability the copy is read through.
	pub root: Ref,
	pub bytes: Bytes,
	pub size: usize,
}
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
	/// The files in the order asked for.
	pub copies: Vec<FileCopy>,
	charge: Charge,
	lease: Box<dyn Any>,
}
/// What a message's files take from the pool, which counts no empty file.
#[derive(Clone, Copy, Default)]
struct Charge {
	files: usize,
	bytes: usize,
}
/// A kept message, named so the send that kept it can give it up.
pub(in crate::session::managed) type Kept = u64;
struct Message {
	id: Kept,
	/// Every file, empty ones included.
	files: usize,
	charge: Charge,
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
}
impl<P: Deadline + Tasks + Clone + 'static> Held<P> {
	pub fn new(platform: P) -> Self {
		Self {
			sources: Sources::new(platform),
			kept: RefCell::new(VecDeque::new()),
			next: Cell::new(0),
		}
	}
	/// Whether `charge` fits beside everything in the pool that no kept message
	/// can give up: files being copied, and a dropped message still being read.
	fn fits(&self, charge: Charge) -> bool {
		let pool = self.sources.usage();
		let (files, bytes) = self.kept.borrow().iter().fold((0, 0), |(files, bytes), message| {
			(files + message.charge.files, bytes + message.charge.bytes)
		});
		pool.files.saturating_sub(files) + charge.files <= policy::MAX_SOURCES
			&& pool.bytes.saturating_sub(bytes) + charge.bytes <= policy::MAX_BYTES
	}
	/// Reserve room for `files`, dropping the oldest kept messages while the
	/// pool is full and dropping one more can still help. The dropped messages
	/// stay dropped if the copy then fails. The new buffers are reserved
	/// before any message is dropped, so both stand until this call returns.
	pub fn reserve(&self, host: &Host, files: &[(usize, FileDescription)]) -> Result<Reservation> {
		let charge = Charge {
			files: files.iter().filter(|(_, file)| file.size() > 0).count(),
			bytes: files.iter().map(|(_, file)| file.size()).sum(),
		};
		if charge.bytes > policy::MAX_BYTES {
			return Err(super::refuse(&policy::Error::Bytes.to_string()));
		}
		let mut copies = Vec::with_capacity(files.len());
		for (_, file) in files {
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
				.map(|((_, file), bytes)| Source::reader(file.clone(), Stored(bytes.clone())))
				.collect();
			match self.sources.hold_local(host, sources) {
				Ok(lent) => {
					return Ok(Reservation {
						copies: files
							.iter()
							.zip(lent.roots())
							.zip(copies)
							.map(|(((index, file), root), bytes)| FileCopy {
								index: *index,
								root: root.clone(),
								bytes,
								size: file.size(),
							})
							.collect(),
						charge,
						lease: Box::new(lent),
					});
				}
				Err(client::Error::Sources(policy::Error::Capacity))
					if self.fits(charge) && self.kept.borrow_mut().pop_front().is_some() => {}
				Err(client::Error::Sources(policy::Error::Capacity)) => {
					return Err(super::refuse(
						"direct files being copied or read leave no room for these, so send them again shortly",
					));
				}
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
			files: reservation.copies.len(),
			charge: reservation.charge,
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
	fn files(count: usize, size: usize) -> Vec<(usize, FileDescription)> {
		(0..count)
			.map(|index| {
				let file = FileDescription::parse("file", "application/octet-stream", size as u64, 0, 0).unwrap();
				(index, file)
			})
			.collect()
	}
	/// Reserve `count` one-byte files and fill each, as a finished copy has.
	fn copied(held: &Held<Platform>, host: &Host, count: usize) -> Reservation {
		let reservation = held.reserve(host, &files(count, 1)).unwrap();
		for copy in &reservation.copies {
			copy.bytes.borrow_mut().push(7);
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
			let root = oldest.copies[0].root.clone();
			held.keep(oldest);
			for _ in 1..policy::MAX_SOURCES / MAX_MESSAGE_FILES {
				held.keep(copied(held, host, MAX_MESSAGE_FILES));
			}
			assert!(matches!(read(host, &root).await, Ok(Argument::Bytes(bytes)) if bytes == [7]));
			let newest = copied(held, host, 1);
			let kept = newest.copies[0].root.clone();
			held.keep(newest);
			let second = copied(held, host, MAX_MESSAGE_FILES);
			let later = second.copies[0].root.clone();
			held.keep(second);
			assert!(read(host, &root).await.is_err(), "the oldest message made room");
			assert!(read(host, &later).await.is_ok(), "only the oldest did");
			assert!(matches!(read(host, &kept).await, Ok(Argument::Bytes(bytes)) if bytes == [7]));
		});
	}
	#[test]
	fn a_message_being_copied_is_not_dropped_for_another() {
		run(async |held, host| {
			let kept = copied(held, host, 1);
			let root = kept.copies[0].root.clone();
			held.keep(kept);
			let most = files(3, rooms_application::files::MAX_FILE_BYTES);
			let rest = files(2, rooms_application::files::MAX_FILE_BYTES);
			let copying = held.reserve(host, &most).unwrap();
			let refusal = held.reserve(host, &rest).err().expect("no room beside the copy");
			assert!(refusal.to_string().contains("being copied or read"), "{refusal}");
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
			let root = message.copies[0].root.clone();
			let kept = held.keep(message);
			held.forget(kept);
			assert!(read(host, &root).await.is_err());
		});
	}
}
