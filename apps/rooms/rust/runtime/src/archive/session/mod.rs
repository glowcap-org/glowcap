//! Session-owned archive effects are admitted synchronously and executed in
//! order. Every recording names its destination. An unavailable archive never
//! becomes implicit local recording.
use crate::{Error, archive::Backend, platform::Platform};
use glowcap::Runtime;
use rooms_application::archive::{Filter, Record, blobs::Reader};
use rooms_application::text::DocumentText;
use rooms_glowcap::client::files::File;
use std::{cell::Cell, rc::Rc, sync::Arc};
use tokio::sync::{OwnedSemaphorePermit, Semaphore, mpsc, oneshot, watch};
mod destination;
pub use destination::{Destination, Restore};
mod capture;
pub use capture::MAX_STREAMS;
mod share;
mod shared_blobs;
mod worker;
use share::Work;
pub use worker::Worker;
pub const MAX_PENDING: usize = 64;
pub const MAX_BYTES: usize = 2 * 1024 * 1024;
pub const MAX_FILE_BYTES: usize = 64 * 1024 * 1024;
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Report {
	pub completed: u64,
	pub refused: u64,
	pub lost_replies: u64,
	pub partial_recordings: u64,
	pub metadata_only_recordings: u64,
}
pub use crate::archive::recording::{FileRecording, MetadataReason, Recorded, Recording, Reply};
/// Retained archive admission, including captures whose replies were abandoned.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Usage {
	pub requests: usize,
	pub bytes: usize,
	pub files: usize,
	pub captures: usize,
}
pub struct SessionArchive<P: Platform>(Rc<State<P>>);
struct State<P: Platform> {
	hosting: crate::archive::hosting::Budget,
	platform: P,
	local_blobs: bool,
	captures: Rc<Cell<usize>>,
	requests: mpsc::Sender<Pending<P>>,
	stop: watch::Sender<bool>,
	done: watch::Receiver<Option<Report>>,
	usage: Rc<Cell<Budget>>,
	capacity: Arc<Semaphore>,
}
#[derive(Clone, Copy, Default)]
struct Budget {
	bytes: usize,
	files: usize,
}
struct Permit {
	usage: Rc<Cell<Budget>>,
	_count: OwnedSemaphorePermit,
	bytes: usize,
	files: usize,
}
impl Drop for Permit {
	fn drop(&mut self) {
		let mut usage = self.usage.get();
		usage.bytes -= self.bytes;
		usage.files -= self.files;
		self.usage.set(usage);
	}
}
// Most requests keep inline custody. Only capture shares it with tasks and buffers.
enum Custody {
	Owned { _permit: Permit },
	Shared { _permit: Rc<Permit> },
}
struct Pending<P: Platform> {
	command: Command<P>,
	_permit: Custody,
}
type Answer<T> = oneshot::Sender<Result<T, Error>>;
enum Command<P: Platform> {
	SharedPage(Filter, u64, usize, glowcap::Resolver),
	SharedReader(shared_blobs::Request<P>),
	SharedRead(Rc<Reader>, u64, usize, glowcap::Resolver),
	Record(
		Destination,
		Record,
		String,
		Option<capture::Capture>,
		FileRecording,
		Answer<Recorded>,
	),
	ClearSource(DocumentText, Answer<()>),
}
impl<P: Platform> SessionArchive<P> {
	pub fn usage(&self) -> Usage {
		let budget = self.0.usage.get();
		Usage {
			requests: MAX_PENDING - self.0.capacity.available_permits(),
			bytes: budget.bytes,
			files: budget.files,
			captures: self.0.captures.get(),
		}
	}

	/// The runtime is borrowed through shared custody. Closing archives never
	/// closes unrelated rooms or direct sessions using that runtime.
	pub fn new<B: Backend>(platform: P, runtime: Rc<Runtime>, backend: B) -> (Self, Worker<B, P>) {
		let (requests, rx) = mpsc::channel(MAX_PENDING);
		let (stop, _) = watch::channel(false);
		let (finished, done) = watch::channel(None);
		let local_blobs = backend.retains_blobs();
		let state = Rc::new(State {
			platform,
			local_blobs,
			captures: Rc::new(Cell::new(0)),
			requests,
			stop,
			done,
			usage: Rc::new(Cell::new(Budget::default())),
			capacity: Arc::new(Semaphore::new(MAX_PENDING)),
			hosting: Default::default(),
		});
		let worker = Worker::new(runtime, backend, state.clone(), rx, finished);
		(Self(state), worker)
	}
	/// Admit on the session LocalSet. File capture starts independently of the
	/// ordered storage queue. Completion reports capture and storage refusal.
	/// Withdrawals retain no file sources.
	/// When pending file bytes reach their ceiling, metadata is still admitted.
	/// The completion reports why its attachment bytes were omitted.
	pub fn record_message(
		&self,
		destination: Destination,
		source: &DocumentText,
		message: &rooms_application::archive::recording::Message<'_>,
		mut sources: Vec<File<P>>,
	) -> Result<Option<Recording>, Error> {
		let Some(record) = rooms_application::archive::recording::message(
			source,
			message,
			sources.iter().map(|file| &file.attachment().description),
		)
		.map_err(Error::invalid_by)?
		else {
			return Ok(None);
		};
		if message.change == rooms_application::room::message::ChangeKind::Withdrawn {
			sources = Vec::new();
		}
		let coordinates = record.coordinates().clone();
		let (mut bytes, mut files) = input_budget(&record, &sources)?;
		let mut retention = if sources.is_empty() {
			FileRecording::NoFiles
		} else {
			FileRecording::Stored
		};
		let metadata = if sources.is_empty() {
			None
		} else if matches!(destination, Destination::Device) && !self.0.local_blobs {
			Some(MetadataReason::BackendUnsupported)
		} else if files > MAX_FILE_BYTES.saturating_sub(self.0.usage.get().files) {
			Some(MetadataReason::PendingBytes)
		} else if sources.len() > capture::MAX_STREAMS.saturating_sub(self.0.captures.get()) {
			Some(MetadataReason::PendingCaptures)
		} else {
			None
		};
		if let Some(reason) = metadata {
			sources = Vec::new();
			retention = FileRecording::MetadataOnly(reason);
			(bytes, files) = input_budget(&record, &sources)?;
		}
		if !sources.is_empty() {
			bytes = bytes.saturating_add(capture::overhead(&sources));
		}
		let nick = if message.kind == rooms_application::archive::ConversationKind::Room {
			message.nick.to_owned()
		} else {
			String::new()
		};
		let completion = self.0.admit_with_custody(
			bytes
				.saturating_add(nick.capacity())
				.saturating_add(destination.retained_bytes()),
			files,
			!sources.is_empty(),
			None,
			|answer, permit| {
				// Shared custody is asked for exactly when there are sources to capture.
				let capture = permit.map(|permit| capture::Capture::start(sources, permit, self.0.captures.clone()));
				Command::Record(destination, record, nick, capture, retention, answer)
			},
		)?;
		Ok(Some(Recording {
			coordinates,
			completion,
		}))
	}
	/// The managed owner fences its producers before this FIFO barrier. Queue
	/// pressure waits for bounded admission. Cancellation leaves erasure owned by
	/// the worker, including retirement of this source's in-flight captures.
	pub async fn clear_source_when_ready(&self, source: &DocumentText) -> Result<(), Error> {
		let mut stop = self.0.stop.subscribe();
		if *stop.borrow() {
			return Err(Error::closed("session archive is closed"));
		}
		let count = tokio::select! {
			permit = self.0.capacity.clone().acquire_owned() => permit.map_err(|_| Error::closed("session archive capacity is closed"))?,
			_ = stop.changed() => return Err(Error::closed("session archive is closed")),
			_ = self.0.requests.closed() => return Err(Error::closed("session archive worker retired")),
		};
		self.0
			.admit_with_custody(source.heap_bytes(), 0, false, Some(count), |answer, _| {
				Command::ClearSource(source.clone(), answer)
			})?
			.wait()
			.await
	}
	pub async fn close(&self) -> Result<Report, Error> {
		self.0.stop.send_replace(true);
		let mut done = self.0.done.clone();
		loop {
			if let Some(report) = done.borrow().clone() {
				return Ok(report);
			}
			done.changed()
				.await
				.map_err(|_| Error::closed("session archive worker did not complete shutdown"))?;
		}
	}
}
impl<P: Platform> Drop for SessionArchive<P> {
	fn drop(&mut self) {
		self.0.stop.send_replace(true);
	}
}

impl<P: Platform> State<P> {
	fn admit_with_custody<T>(
		&self,
		bytes: usize,
		files: usize,
		shared: bool,
		count: Option<OwnedSemaphorePermit>,
		make: impl FnOnce(Answer<T>, Option<Rc<Permit>>) -> Command<P>,
	) -> Result<Reply<T>, Error> {
		self.enqueue(bytes, files, shared, count, |permit| {
			let (answer, reply) = oneshot::channel();
			Ok((make(answer, permit), Reply::from_receiver(reply)))
		})
	}
	fn enqueue<T>(
		&self,
		bytes: usize,
		files: usize,
		shared: bool,
		count: Option<OwnedSemaphorePermit>,
		make: impl FnOnce(Option<Rc<Permit>>) -> Result<(Command<P>, T), Error>,
	) -> Result<T, Error> {
		if *self.stop.borrow() {
			return Err(Error::closed("session archive is closed"));
		}
		let mut usage = self.usage.get();
		if bytes > MAX_BYTES.saturating_sub(usage.bytes) || files > MAX_FILE_BYTES.saturating_sub(usage.files) {
			return Err(Error::busy("session archive is at its pending-work ceiling"));
		}
		let count = match count {
			Some(permit) => permit,
			None => self
				.capacity
				.clone()
				.try_acquire_owned()
				.map_err(|_| Error::busy("session archive is at its pending-work ceiling"))?,
		};
		let slot = self
			.requests
			.try_reserve()
			.map_err(|_| Error::closed("session archive queue is unavailable"))?;
		usage.bytes += bytes;
		usage.files += files;
		self.usage.set(usage);
		let permit = Permit {
			usage: self.usage.clone(),
			_count: count,
			bytes,
			files,
		};
		let (custody, shared) = if shared {
			let permit = Rc::new(permit);
			(
				Custody::Shared {
					_permit: permit.clone(),
				},
				Some(permit),
			)
		} else {
			(Custody::Owned { _permit: permit }, None)
		};
		let (command, result) = make(shared)?;
		slot.send(Pending {
			command,
			_permit: custody,
		});
		Ok(result)
	}
}

fn input_budget<P: Platform>(record: &Record, sources: &Vec<File<P>>) -> Result<(usize, usize), Error> {
	let files = sources
		.iter()
		.try_fold(0usize, |n, s| n.checked_add(s.attachment().description.size()))
		.ok_or_else(|| Error::invalid("archive file budget overflow"))?;
	let bytes = sources.iter().fold(
		record
			.retained_bytes()
			.saturating_add(sources.capacity().saturating_mul(core::mem::size_of::<File<P>>())),
		|bytes, source| bytes.saturating_add(source.retained_heap_bytes()),
	);
	Ok((bytes, files))
}
