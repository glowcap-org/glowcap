//! Direct files this session keeps in memory for the people it sent them to.
//! A client that sends through a session access may leave when its send
//! settles, so the session copies each of its files once and serves the copy
//! until the session ends or newer files need the space. Nothing is stored.
//! A copy belongs to the line it was sent with: pausing or revoking the access
//! that sent it takes neither back from the person who received them.
use glowcap::{Host, Ref, Result};
use rooms_application::files::{FileDescription, sources as policy};
use rooms_glowcap::client::{
	Deadline, Tasks,
	sources::{Reader, Source, Sources},
};
use std::{
	any::Any,
	cell::RefCell,
	collections::VecDeque,
	future::{Future, ready},
	pin::Pin,
	rc::{Rc, Weak},
};

/// One file's bytes, appended by the upload that copies them and read by
/// offset afterwards.
type Bytes = Rc<RefCell<Vec<u8>>>;
/// One file being copied into the pool.
pub(super) struct FileCopy {
	/// The file's place in its message.
	pub index: usize,
	/// The capability the copy is read through.
	pub root: Ref,
	pub bytes: Bytes,
	pub size: usize,
}
impl FileCopy {
	/// The bytes not copied yet.
	pub fn remaining(&self) -> usize {
		self.size - self.bytes.borrow().len()
	}
}
struct Copied(Bytes);
impl Reader for Copied {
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
/// gives the space back and expires the capabilities.
pub(in crate::session::managed) struct Reservation {
	/// The files in the order asked for.
	pub(super) copies: Vec<FileCopy>,
	message: Message,
	messages: Messages,
}
impl Reservation {
	/// Keep a copied message's files readable from here on, and drop the oldest
	/// kept messages past the pool's file limit. The pool does not count an
	/// empty file, so this count is what bounds them.
	pub fn keep(self) -> Kept {
		let message = Rc::new(self.message);
		let kept = Kept {
			message: Rc::downgrade(&message),
			messages: self.messages.clone(),
		};
		let mut messages = self.messages.borrow_mut();
		messages.push_back(message);
		while messages.iter().map(|message| message.files).sum::<usize>() > policy::MAX_SOURCES {
			messages.pop_front();
		}
		kept
	}
}
/// What a message's files take from the pool, which counts no empty file.
#[derive(Clone, Copy)]
struct Size {
	files: usize,
	bytes: usize,
}
impl Size {
	/// Whether this fits the pool beside `used`.
	fn fits_beside(self, used: Self) -> bool {
		used.files + self.files <= policy::MAX_SOURCES && used.bytes + self.bytes <= policy::MAX_BYTES
	}
}
struct Message {
	/// Every file, empty ones included.
	files: usize,
	size: Size,
	/// Dropping the lease expires the files.
	_lease: Box<dyn Any>,
}
/// Kept messages, oldest first.
type Messages = Rc<RefCell<VecDeque<Rc<Message>>>>;
/// A kept message, held by the send that kept it.
pub(in crate::session::managed) struct Kept {
	message: Weak<Message>,
	messages: Messages,
}
impl Kept {
	/// Give the message up, because its line was never sent.
	pub fn forget(&self) {
		self.messages
			.borrow_mut()
			.retain(|message| !std::ptr::eq(Rc::as_ptr(message), self.message.as_ptr()));
	}
}
/// The session's one pool of copied direct files, under the same file, byte
/// and read limits a sending client's pool has. `Sources` never drops a leased
/// file, and every copy here is leased, so the pool chooses which message to
/// drop.
pub(in crate::session::managed) struct Pool<P: Tasks> {
	sources: Sources<P>,
	kept: Messages,
}
impl<P: Deadline + Tasks + Clone + 'static> Pool<P> {
	pub fn new(platform: P) -> Self {
		Self {
			sources: Sources::new(platform),
			kept: Messages::default(),
		}
	}
	/// Everything the pool holds.
	fn used(&self) -> Size {
		let usage = self.sources.usage();
		Size {
			files: usage.files,
			bytes: usage.bytes,
		}
	}
	/// What no kept message can give up: files being copied, and a dropped
	/// message still being read.
	fn pinned(&self) -> Size {
		self.kept.borrow().iter().fold(self.used(), |pinned, message| Size {
			files: pinned.files.saturating_sub(message.size.files),
			bytes: pinned.bytes.saturating_sub(message.size.bytes),
		})
	}
	/// Reserve space for `files`, dropping the oldest kept messages while the
	/// pool is full and the files fit beside the rest. The dropped messages
	/// stay dropped if the copy then fails. A kept message someone is reading
	/// when it is dropped keeps its space until that read ends, and the request
	/// is then refused after the drop. The new buffers are allocated before any
	/// message is dropped, because allocation can fail and a drop cannot be
	/// undone.
	pub fn reserve(&self, host: &Host, files: &[(usize, FileDescription)]) -> Result<Reservation> {
		let size = Size {
			files: files.iter().filter(|(_, file)| file.size() > 0).count(),
			bytes: files.iter().map(|(_, file)| file.size()).sum(),
		};
		if size.bytes > policy::MAX_BYTES {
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
		while !size.fits_beside(self.used()) {
			if !size.fits_beside(self.pinned()) {
				return Err(super::refuse(
					"direct files being copied or read leave no space for these, so send them again shortly",
				));
			}
			self.kept.borrow_mut().pop_front();
		}
		let sources = files
			.iter()
			.zip(&copies)
			.map(|((_, file), bytes)| Source::reader(file.clone(), Copied(bytes.clone())))
			.collect();
		let lent = self
			.sources
			.lend_local(host, sources)
			.map_err(|error| super::refuse(&error.to_string()))?;
		Ok(Reservation {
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
			message: Message {
				files: files.len(),
				size,
				_lease: Box::new(lent),
			},
			messages: self.kept.clone(),
		})
	}
}
#[cfg(test)]
mod tests {
	//! The pool's space is taken, kept, given up, and reclaimed oldest first.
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
	fn copied(pool: &Pool<Platform>, host: &Host, count: usize) -> Reservation {
		let reservation = pool.reserve(host, &files(count, 1)).unwrap();
		for copy in &reservation.copies {
			copy.bytes.borrow_mut().push(7);
		}
		reservation
	}
	async fn read(host: &Host, root: &Ref) -> Result<Argument> {
		host.send(root, READ, &[Argument::Integer(0), Argument::Integer(1)])
			.await
	}
	async fn scenario(test: impl AsyncFnOnce(&Pool<Platform>, &Host)) {
		let runtime = Runtime::open(RuntimeConfig::providers([tcp::provider(tcp::Config::default())]))
			.await
			.unwrap();
		test(&Pool::new(Platform), runtime.host()).await;
		runtime.close(PendingWork::Cancel).await.unwrap();
	}
	fn run(test: impl AsyncFnOnce(&Pool<Platform>, &Host)) {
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
	fn a_kept_message_is_read_until_newer_files_need_its_space() {
		run(async |pool, host| {
			let mut roots = Vec::new();
			for _ in 0..policy::MAX_SOURCES / MAX_MESSAGE_FILES {
				let message = copied(pool, host, MAX_MESSAGE_FILES);
				roots.push(message.copies[0].root.clone());
				message.keep();
			}
			let reads = async |root| matches!(read(host, root).await, Ok(Argument::Bytes(bytes)) if bytes == [7]);
			assert!(reads(&roots[0]).await, "a full pool still reads its oldest message");
			// One file needs one message's space, and a whole message then needs
			// one more.
			copied(pool, host, 1).keep();
			assert!(!reads(&roots[0]).await, "the oldest message made space");
			assert!(reads(&roots[1]).await, "only the oldest did");
			let newest = copied(pool, host, MAX_MESSAGE_FILES);
			let root = newest.copies[0].root.clone();
			newest.keep();
			assert!(!reads(&roots[1]).await, "the next oldest made space");
			assert!(reads(&roots[2]).await, "only the next oldest did");
			assert!(reads(&root).await);
		});
	}
	#[test]
	fn a_message_being_copied_is_not_dropped_for_another() {
		run(async |pool, host| {
			let kept = copied(pool, host, 1);
			let root = kept.copies[0].root.clone();
			kept.keep();
			let most = files(3, rooms_application::files::MAX_FILE_BYTES);
			let rest = files(2, rooms_application::files::MAX_FILE_BYTES);
			let whole = files(5, rooms_application::files::MAX_FILE_BYTES);
			let refusal = pool.reserve(host, &whole).err().expect("more than the pool holds");
			assert_eq!(
				refusal.to_string(),
				super::super::refuse(&policy::Error::Bytes.to_string()).to_string()
			);
			let copying = pool.reserve(host, &most).unwrap();
			let refusal = pool.reserve(host, &rest).err().expect("no space beside the copy");
			assert!(refusal.to_string().contains("being copied or read"), "{refusal}");
			assert!(read(host, &root).await.is_ok(), "the refusal dropped nothing");
			drop(copying);
			pool.reserve(host, &rest).unwrap();
		});
	}
	#[test]
	fn empty_files_are_bounded_by_their_count() {
		run(async |pool, host| {
			for _ in 0..2 * policy::MAX_SOURCES / MAX_MESSAGE_FILES {
				pool.reserve(host, &files(MAX_MESSAGE_FILES, 0)).unwrap().keep();
			}
			let files: usize = pool.kept.borrow().iter().map(|message| message.files).sum();
			assert_eq!(files, policy::MAX_SOURCES);
		});
	}
	#[test]
	fn a_forgotten_message_expires() {
		run(async |pool, host| {
			let other = copied(pool, host, 1);
			let kept = other.copies[0].root.clone();
			other.keep();
			let message = copied(pool, host, 1);
			let root = message.copies[0].root.clone();
			message.keep().forget();
			assert!(read(host, &root).await.is_err());
			assert!(read(host, &kept).await.is_ok(), "only the forgotten message expired");
		});
	}
}
