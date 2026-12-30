use super::SessionArchive;
use crate::archive::Backend;
use glowcap::{PendingWork, Runtime, RuntimeConfig};
use rooms_application::archive::{
	ConversationKind, Filter, Record,
	index::{Index, Page},
};
use rooms_glowcap::client::{archive::Archive, files::File};
use rooms_platform::HostPlatform;
use rooms_runtime::{
	Error,
	archive::session::{Destination, MAX_BYTES, MAX_PENDING, Recording},
};
use std::{
	cell::{Cell, RefCell},
	rc::Rc,
};
use tokio::sync::Notify;
#[path = "admission_tests.rs"]
mod admission_tests;
mod recording_tests;
pub(super) struct Memory {
	index: Rc<RefCell<Index>>,
	blocked: Rc<Cell<bool>>,
	erase_fails: Rc<Cell<bool>>,
	put_fails: Rc<Cell<Option<rooms_application::archive::Kind>>>,
	attempts: Rc<RefCell<Vec<rooms_application::archive::Kind>>>,
	gate: Rc<Notify>,
	started: Rc<Notify>,
}
impl Memory {
	pub(super) fn new() -> Self {
		Self {
			index: Rc::new(RefCell::new(Index::new(5000).unwrap())),
			blocked: Rc::new(Cell::new(false)),
			erase_fails: Rc::new(Cell::new(false)),
			put_fails: Rc::new(Cell::new(None)),
			attempts: Rc::new(RefCell::new(Vec::new())),
			gate: Rc::new(Notify::new()),
			started: Rc::new(Notify::new()),
		}
	}
}
impl Backend for Memory {
	async fn clear_source(&mut self, _: &rooms_application::text::DocumentText) -> Result<(), Error> {
		if self.erase_fails.get() {
			return Err(Error::storage_message("forced erase refusal"));
		}
		self.index.borrow_mut().clear();
		Ok(())
	}
	async fn put(&mut self, record: Record) -> Result<u64, Error> {
		self.attempts.borrow_mut().push(record.kind());
		self.started.notify_one();
		if self.blocked.get() {
			self.gate.notified().await;
		}
		if self.put_fails.get() == Some(record.kind()) {
			return Err(Error::storage_message("forced write refusal"));
		}
		let mut index = self.index.borrow_mut();
		let revision = index.revision() + 1;
		index.apply(revision, record).map_err(Error::archive)?;
		Ok(revision)
	}
	async fn read(&mut self, filter: &Filter, after: u64, limit: usize) -> Result<Page, Error> {
		self.index.borrow().read(filter, after, limit).map_err(Error::archive)
	}
}
async fn runtime() -> Rc<Runtime> {
	Rc::new(Runtime::open(RuntimeConfig::providers([])).await.unwrap())
}
/// A refused erasure holds every read and recording behind it, so nothing the
/// person asked to erase is served or added to.
#[tokio::test]
async fn a_refused_erasure_holds_reads_and_recordings_until_it_succeeds() {
	rooms_testing::local_set::run(async {
		let runtime = runtime().await;
		let backend = Memory::new();
		let erase_fails = backend.erase_fails.clone();
		let index = backend.index.clone();
		let (owner, worker) = SessionArchive::new(HostPlatform, runtime.clone(), backend);
		let worker = tokio::task::spawn_local(worker.run());
		let history = Archive::local(
			runtime.host().clone(),
			HostPlatform,
			owner.local_reader(runtime.host(), Filter::default()).unwrap(),
		);
		recording_tests::admit(&owner, "garden", ConversationKind::Direct, 1)
			.completion
			.wait()
			.await
			.unwrap();
		assert_eq!(history.read_all(&Filter::default()).await.unwrap().len(), 1);
		erase_fails.set(true);
		assert!(owner.clear_source_when_ready(&"source".into()).await.is_err());
		assert!(history.read_all(&Filter::default()).await.is_err());
		let refused = recording_tests::admit(&owner, "garden", ConversationKind::Direct, 2);
		assert!(refused.completion.wait().await.is_err());
		assert_eq!(index.borrow().revision(), 1);
		erase_fails.set(false);
		assert!(history.read_all(&Filter::default()).await.unwrap().is_empty());
		assert_eq!(index.borrow().revision(), 1);
		let report = owner.close().await.unwrap();
		assert_eq!(worker.await.unwrap(), report);
		assert!(history.read_all(&Filter::default()).await.is_err());
		assert!(recording_tests::try_admit(&owner, "garden", ConversationKind::Direct, 3).is_err());
		runtime.close(PendingWork::Cancel).await.unwrap();
	})
	.await;
}
#[tokio::test]
async fn admission_counts_abandoned_observations_and_close_drains_the_queue() {
	rooms_testing::local_set::run(async {
		let runtime = runtime().await;
		let (owner, worker) = SessionArchive::new(rooms_platform::HostPlatform, runtime.clone(), Memory::new());
		let mut replies = Vec::new();
		for _ in 0..MAX_PENDING {
			replies.push(recording_tests::admit(&owner, "garden", ConversationKind::Direct, 1).completion);
		}
		drop(replies.pop());
		assert!(recording_tests::try_admit(&owner, "garden", ConversationKind::Direct, 1).is_err());
		let mut closing = Box::pin(owner.close());
		assert!(
			core::future::Future::poll(
				closing.as_mut(),
				&mut std::task::Context::from_waker(std::task::Waker::noop())
			)
			.is_pending()
		);
		let worker = tokio::task::spawn_local(worker.run());
		for reply in replies {
			reply.wait().await.unwrap();
		}
		let report = owner.close().await.unwrap();
		assert_eq!(report.completed, MAX_PENDING as u64);
		assert_eq!(report.lost_replies, 1);
		assert_eq!(worker.await.unwrap(), report);
		runtime.close(PendingWork::Cancel).await.unwrap();
	})
	.await;
}
