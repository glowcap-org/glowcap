//! Optional durable resources on an existing Host. Zig owns policy and commit
//! decisions. The Rust projection owns callbacks, handles, and storage jobs.
#[cfg(target_arch = "wasm32")]
pub(crate) mod browser;
mod content;
mod reads;
pub use reads::{ReadInterface, ReadMethod, ReadScopeBounds};
#[cfg(not(target_arch = "wasm32"))]
mod archive;
mod content_graph;
mod creation;
#[cfg(not(target_arch = "wasm32"))]
mod executor;
#[cfg(not(target_arch = "wasm32"))]
mod lmdb;
#[cfg(not(target_arch = "wasm32"))]
mod sqlite;
#[cfg(not(target_arch = "wasm32"))]
mod volatile;
#[cfg(not(target_arch = "wasm32"))]
pub use archive::OpenMode;
pub use creation::StagedResource;
#[cfg(not(target_arch = "wasm32"))]
pub use executor::Engine;
#[cfg(not(target_arch = "wasm32"))]
pub(crate) use executor::Executor;
#[cfg(not(target_arch = "wasm32"))]
pub use lmdb::Lmdb;
#[cfg(not(target_arch = "wasm32"))]
pub use sqlite::Sqlite;
#[cfg(not(target_arch = "wasm32"))]
pub use volatile::Volatile;
mod continuation;
pub use continuation::{Continuation, ContinuationBounds, ContinuationReservation, PendingContinuation};
mod effect_execution;
#[cfg(target_arch = "wasm32")]
pub use browser::{BrowserStorageFence, BrowserStoreLock, StorageStatistics};
pub use effect_execution::{EffectExecution, EffectExecutionBounds, EffectResult};
mod limits;
pub use limits::Limits;
mod size;
pub use size::StoreSize;
mod control_outcome;
mod descriptions;
pub use control_outcome::ControlConflict;
mod observation;
pub use observation::{
	ObservationCursor, ObservationDescription, ObservationNotices, ObservedDescription, UseDescription, UseSnapshot,
};
mod live;
mod policy;
pub use descriptions::{
	AccessStatus, BoundOperator, ControlDescription, ControlSnapshot, GrantDescription, InventoryPage, PolicyBound,
	PolicyDescription,
};
mod registration;
pub use live::{LiveIncarnation, LiveMarker};
#[cfg(all(test, not(target_arch = "wasm32")))]
mod tests;
#[cfg(not(target_arch = "wasm32"))]
pub(crate) mod work;
#[cfg(not(target_arch = "wasm32"))]
use crate::Ref;
use crate::host::HostShared;
use crate::sys::loam as ffi;
use crate::{Error, Host, Result};
#[cfg(target_arch = "wasm32")]
pub(crate) use browser::work;
pub use content::{
	BoundResource, Call, Content, Delivery, ForwardAdmission, ForwardWork, Invocation, Method, ReferenceRequest,
	Registration, ResourceId, Retry,
};
pub use content_graph::{Graph, GraphField, GraphPage, Page, PageSchema, Pages};
mod invocation_bounds;
pub use invocation_bounds::{InvocationBounds, ValueBounds};
mod staging_bounds;
pub use policy::{
	ControlPowers, IssuePolicy, KindRule, Operator, Policy, PolicyValue, Requirement, Scope, control_revision,
	parse_control_revision,
};
pub use staging_bounds::StagingBounds;
use std::cell::{Cell, RefCell};
use std::rc::{Rc, Weak};

/// Return-code vocabulary shared with the storage archive.
pub const RECOVERY_REQUIRED: i32 = ffi::GLOWCAP_LOAM_ERR_RECOVERY_REQUIRED;
pub const STALE_COMPLETION: i32 = ffi::GLOWCAP_LOAM_ERR_STALE_COMPLETION;
pub const DENIED: i32 = ffi::GLOWCAP_LOAM_ERR_DENIED;
pub const UNCHANGED: i32 = ffi::GLOWCAP_LOAM_ERR_UNCHANGED;
pub const WOULD_BLOCK: i32 = crate::sys::WOULD_BLOCK;
pub const APPLICATION_REFUSED: i32 = ffi::GLOWCAP_LOAM_ERR_APPLICATION;
pub const CORRUPT: i32 = ffi::GLOWCAP_LOAM_ERR_CORRUPT;
/// The store has no room for a write. It still reads, deletes and collects.
pub const FULL: i32 = ffi::GLOWCAP_LOAM_ERR_FULL;

/// Construct a content callback refusal. The callback boundary
/// reports APPLICATION_REFUSED to Zig. Local detail is not forwarded or queued.
/// The application must record it before returning when it needs that diagnostic.
pub fn refusal(message: impl Into<String>) -> Error {
	Error::with_detail(APPLICATION_REFUSED, message.into())
}

pub(super) fn invalid(message: &str) -> Error {
	Error::with_detail(crate::sys::ERR_INVALID_ARGUMENT, message.to_owned())
}
pub(super) fn check(code: i32) -> Result<()> {
	if code == crate::sys::OK {
		return Ok(());
	}
	let detail = crate::error_slot::read_slot(ffi::glowcap_loam_last_error).unwrap_or_default();
	Err(Error::with_detail(code, detail))
}
#[derive(Clone, Copy)]
pub struct Schema {
	pub id: u64,
	pub version: u32,
	pub max_payload: usize,
	pub max_edges: usize,
}
impl Schema {
	fn raw(self) -> ffi::GlowcapLoamSchema {
		ffi::GlowcapLoamSchema {
			id: self.id,
			version: self.version,
			max_payload: self.max_payload,
			max_edges: self.max_edges,
		}
	}
	/// Maximum encoded record bytes, including envelope and checksum. The
	/// shared writer derives this without allocation or storage access. It does
	/// not admit the schema or guarantee available backend capacity.
	pub fn encoded_size_bound(self) -> Result<usize> {
		let mut bytes = 0;
		check(
			// SAFETY: `self.raw()` is a temporary `GlowcapLoamSchema` that lives to the end of this statement and the
			// callee only reads it; `bytes` is a local out-parameter the callee writes.
			unsafe { ffi::glowcap_loam_schema_size_bound(&self.raw(), &mut bytes) },
		)?;
		Ok(bytes)
	}
}
/// Trusted persisted names. Serialization carries metadata, never invocation
/// authority. Restoration validates the committed rooted endpoint before use.
#[derive(Clone, Copy)]
pub struct Resource {
	raw: ffi::GlowcapLoamResource,
}
impl Resource {
	pub fn encode(self) -> [u8; 99] {
		let mut bytes = [0u8; 99];
		bytes[..33].copy_from_slice(&self.raw.owner.key);
		bytes[33..66].copy_from_slice(&self.raw.r#use.key);
		bytes[66..].copy_from_slice(&self.raw.control.key);
		bytes
	}
	pub fn decode(bytes: [u8; 99]) -> Self {
		Self {
			raw: ffi::GlowcapLoamResource {
				owner: ffi::GlowcapLoamObject {
					key: bytes[..33].try_into().expect("fixed owner key"),
				},
				r#use: ffi::GlowcapLoamObject {
					key: bytes[33..66].try_into().expect("fixed use key"),
				},
				control: ffi::GlowcapLoamObject {
					key: bytes[66..].try_into().expect("fixed control key"),
				},
			},
		}
	}
}
/// Exclusive storage persistence owner. Opening and fresh creation perform
/// blocking startup I/O. Call them before admitting application traffic.
pub struct Store {
	inner: Rc<StoreInner>,
}
pub(super) struct StoreInner {
	#[cfg(not(target_arch = "wasm32"))]
	executor: std::sync::Arc<dyn Executor>,
	#[cfg(not(target_arch = "wasm32"))]
	released: Cell<bool>,
	#[cfg(target_arch = "wasm32")]
	backend: browser::Storage,
	#[cfg(target_arch = "wasm32")]
	creation_outcome: Cell<Option<i32>>,
	#[cfg(target_arch = "wasm32")]
	creation_active: Cell<bool>,
	#[cfg(target_arch = "wasm32")]
	creation_changed: tokio::sync::Notify,
	store: *mut ffi::GlowcapLoamStore,
	pending_creation: RefCell<Option<Resource>>,
}
impl Store {
	/// Committed record bytes, excluding indexes, collection work and engine pages.
	pub fn record_bytes(&self) -> Result<u64> {
		self.inner.live()?;
		let mut bytes = 0;
		// SAFETY: The live Store owns the handle and the local output lasts through the call.
		check(unsafe { ffi::glowcap_loam_store_record_bytes(self.inner.store, &mut bytes) })?;
		Ok(bytes)
	}
	pub fn attach(&self, host: &Host, registrations: Vec<Registration>) -> Result<Attachment> {
		self.inner.live()?;
		let shared = host.shared();
		shared.guard_handle()?;
		let diagnostics = shared.retained_context();
		let prepared = registration::Prepared::new(registrations, diagnostics, shared.diagnostic_id());
		let mut raw = core::ptr::null_mut();
		check(
			// SAFETY: `self.inner.store` is the `GlowcapLoamStore` handle the `StoreInner` this `Store` holds owns;
			// `shared.raw()` is the Host handle, non-null after `guard_handle`; `prepared.declarations` is a local
			// `Vec` whose pointer and length stay live for the call, and the content contexts it points into live in
			// `prepared.callbacks`, which moves into the `AttachmentInner` that releases the attachment before dropping
			// them; `content::entropy` is an `extern "C"` function and the null context is unused; `raw` is an
			// out-parameter the callee fills.
			unsafe {
				ffi::glowcap_loam_attach(
					self.inner.store,
					shared.raw(),
					prepared.declarations.as_ptr(),
					prepared.declarations.len(),
					Some(content::entropy),
					core::ptr::null_mut(),
					&mut raw,
				)
			},
		)?;
		let inner = Rc::new(AttachmentInner {
			raw: Cell::new(raw),
			store: Rc::clone(&self.inner),
			host: shared,
			callbacks: RefCell::new(Some(prepared.callbacks)),
			driving: Cell::new(false),
			progress_changed: Default::default(),
			storage_jobs: Cell::new(0),
			release_refusal_reported: Cell::new(false),
			work_refusal_reported: Cell::new(false),
			#[cfg(test)]
			stuck: Cell::new(false),
			#[cfg(target_arch = "wasm32")]
			active_restores: Cell::new(0),
			#[cfg(target_arch = "wasm32")]
			restores_changed: Default::default(),
		});
		if let Some(callbacks) = inner.callbacks.borrow_mut().as_mut() {
			for callback in callbacks {
				callback.owner = Rc::downgrade(&inner);
			}
		}
		inner.host.loam.register(&inner);
		Ok(Attachment { inner: Some(inner) })
	}
}
impl StoreInner {
	#[cfg(not(target_arch = "wasm32"))]
	fn live(&self) -> Result<()> {
		if self.released.get() {
			Err(invalid("store is closed"))
		} else {
			Ok(())
		}
	}
	#[cfg(not(target_arch = "wasm32"))]
	fn close(&self) -> Result<()> {
		if self.released.get() {
			return Ok(());
		}
		// A refusal such as Busy keeps the storage owner alive for a retry.
		let rc = self.executor.release();
		self.released.set(crate::sys::release_result_consumed(rc));
		self.executor.check(crate::sys::release_result_code(rc))
	}
}
impl Drop for StoreInner {
	fn drop(&mut self) {
		#[cfg(not(target_arch = "wasm32"))]
		if let Err(error) = self.close() {
			crate::record_runtime_failure(crate::FailureLayer::Binding, "loam-store.release", error);
			if !self.released.get() {
				crate::finalizer::park_loam_store(std::sync::Arc::clone(&self.executor));
			}
		}
		#[cfg(target_arch = "wasm32")]
		self.backend.retire(self.store);
	}
}
pub struct Attachment {
	inner: Option<Rc<AttachmentInner>>,
}
pub(crate) struct AttachmentInner {
	raw: Cell<*mut ffi::GlowcapLoamAttachment>,
	store: Rc<StoreInner>,
	pub(super) host: Rc<HostShared>,
	// This fixed Vec never grows after publishing element addresses to Zig.
	// Moving its owner preserves those addresses through Busy and workers.
	callbacks: RefCell<Option<Vec<content::Callback>>>,
	driving: Cell<bool>,
	progress_changed: tokio::sync::Notify,
	// Storage work runs as Host tasks that outlive the pass that started
	// them. This count belongs to those physical jobs, not to any caller.
	storage_jobs: Cell<usize>,
	release_refusal_reported: Cell<bool>,
	work_refusal_reported: Cell<bool>,
	/// The core refuses to advance this attachment.
	#[cfg(test)]
	stuck: Cell<bool>,
	#[cfg(target_arch = "wasm32")]
	active_restores: Cell<usize>,
	#[cfg(target_arch = "wasm32")]
	restores_changed: tokio::sync::Notify,
}
impl Attachment {
	/// Collect after `growth_bytes` of growth above the baseline, then above
	/// each completed cycle, and when a write is refused for room. Pass zero
	/// to count records from previous openings.
	/// The ordinary storage worker runs at most one bounded batch per advance.
	/// One attachment of a store schedules collection at a time.
	pub fn collect_after(&self, baseline_bytes: u64, growth_bytes: u64, work_limit: usize) -> Result<()> {
		let owner = self.inner()?;
		owner.host.guard_handle()?;
		// SAFETY: The open attachment holds its handle for this synchronous configuration call.
		check(unsafe { ffi::glowcap_loam_collect_after(owner.raw.get(), baseline_bytes, growth_bytes, work_limit) })?;
		owner.host.kick_committed();
		Ok(())
	}
	/// Send no further collection batch. One already with the worker finishes.
	/// [`Attachment::close`] stops collection itself.
	pub fn stop_collecting(&self) -> Result<()> {
		let owner = self.inner()?;
		owner.host.guard_handle()?;
		// SAFETY: The open attachment holds its handle for this synchronous configuration call.
		check(unsafe { ffi::glowcap_loam_collect_stop(owner.raw.get()) })
	}
	fn inner(&self) -> Result<&Rc<AttachmentInner>> {
		self.inner
			.as_ref()
			.filter(|owner| !owner.raw.get().is_null())
			.ok_or_else(|| invalid("attachment is closed"))
	}
	#[cfg(not(target_arch = "wasm32"))]
	pub async fn restore(&self, resource: Resource) -> Result<(Ref, Ref)> {
		let owner = self.inner()?;
		let restore = |object: &ffi::GlowcapLoamObject| -> Result<Ref> {
			// SAFETY: `GlowcapReference` is a plain C struct of integers and null pointers; all-zero is a valid value,
			// and the callee fills it before it is read.
			let mut raw = unsafe { core::mem::zeroed() };
			owner
				.store
				.executor
				.check(owner.store.executor.restore(owner.raw.get(), object, &mut raw))?;
			Ok(Ref::owned(&owner.host, raw.id))
		};
		let use_ref = owner.behind_commit(|| restore(&resource.raw.r#use)).await?;
		let control = owner.behind_commit(|| restore(&resource.raw.control)).await?;
		Ok((use_ref, control))
	}
	pub async fn close(&mut self) -> Result<()> {
		let Some(owner) = self.inner.as_ref().map(Rc::clone) else {
			return Ok(());
		};
		#[cfg(target_arch = "wasm32")]
		while owner.active_restores.get() != 0 {
			owner.restores_changed.notified().await;
		}
		owner.stop_collecting()?;
		// A reply may arrive before the task driving its physical work retires.
		// Join that owner rather than racing its final portable completion.
		// Each drain may start works whose completions owe another advance,
		// so close runs to the pass that leaves nothing in flight.
		loop {
			owner.join_progress().await;
			owner.drive().await?;
			if owner.storage_jobs.get() == 0 {
				break;
			}
		}
		owner.try_close()?;
		self.inner.take();
		Ok(())
	}
}
impl Drop for Attachment {
	fn drop(&mut self) {
		if let Some(owner) = self.inner.take()
			&& !owner.close_from_drop()
		{
			owner.host.kick_committed();
			crate::finalizer::park_loam(owner);
		}
	}
}
impl AttachmentInner {
	fn work_started(&self) {
		self.storage_jobs.set(self.storage_jobs.get() + 1);
	}
	/// Called once per work at its physical retirement, after its completion
	/// reached the core or was parked. The core then reports the advance it
	/// owes through `pending`.
	fn work_retired(&self) {
		self.storage_jobs.set(self.storage_jobs.get() - 1);
		self.progress_changed.notify_waiters();
	}
	/// A restore that needs a storage read refuses as stale while one of this
	/// attachment's commits is in flight, because the engine may already hold
	/// the next revision. Retiring that work installs its completion.
	fn waits_on_commit(&self, error: &Error) -> bool {
		error.code() == ffi::GLOWCAP_LOAM_ERR_STALE_COMPLETION && self.storage_jobs.get() != 0
	}
	#[cfg(not(target_arch = "wasm32"))]
	async fn behind_commit<T>(&self, mut attempt: impl FnMut() -> Result<T>) -> Result<T> {
		loop {
			match attempt() {
				Err(error) if self.waits_on_commit(&error) => self.join_progress().await,
				outcome => return outcome,
			}
		}
	}
	/// Advance this attachment and drain its Host, for a caller waiting on its
	/// storage. Another attachment's failure is not that caller's.
	async fn drive(self: &Rc<Self>) -> Result<()> {
		if !crate::trampoline::inside_turn() && !self.host.raw().is_null() {
			self.progress()?;
		}
		self.host.drain().await.map(|_| ())
	}
	/// A cycle over a large store is minutes of batches. A close finishes the
	/// one in flight and leaves the rest to the next opening.
	fn stop_collecting(&self) -> Result<()> {
		if self.raw.get().is_null() {
			return Ok(());
		}
		// SAFETY: The handle is non-null and this owner releases it only in `try_close`.
		check(unsafe { ffi::glowcap_loam_collect_stop(self.raw.get()) })
	}
	async fn join_progress(&self) {
		loop {
			let changed = self.progress_changed.notified();
			tokio::pin!(changed);
			changed.as_mut().enable();
			if !self.driving.get() && self.storage_jobs.get() == 0 {
				return;
			}
			changed.await;
		}
	}
	pub(crate) fn close_from_drop(&self) -> bool {
		match self.try_close() {
			Ok(()) => true,
			Err(error) => {
				if !self.release_refusal_reported.replace(true) {
					self.host.report_host_failure("host.storage", &error);
				}
				false
			}
		}
	}
	/// List a finished work that the core refuses to release. Its retry meets
	/// the same refusal, so the attachment lists only the first.
	pub(super) fn report_work_refusal(&self, error: &Error) {
		if !self.work_refusal_reported.replace(true) {
			self.host.report_host_failure("host.storage", error);
		}
	}
	pub(crate) fn try_close(&self) -> Result<()> {
		if self.raw.get().is_null() {
			return Ok(());
		}
		#[cfg(target_arch = "wasm32")]
		if self.active_restores.get() != 0 {
			return Err(crate::Error::with_detail(
				crate::sys::WOULD_BLOCK,
				"Loam restores still own the attachment".into(),
			));
		}
		// SAFETY: `self.raw.get()` is this `AttachmentInner`'s non-null handle from `glowcap_loam_attach`, released
		// only by its teardown; a refusal such as Busy preserves the handle, so it is cleared only after this call
		// succeeds.
		check(unsafe { ffi::glowcap_loam_attachment_release(self.raw.get()) })?;
		self.raw.set(core::ptr::null_mut());
		self.callbacks.borrow_mut().take();
		Ok(())
	}
	#[cfg(not(target_arch = "wasm32"))]
	pub(crate) fn pending(&self) -> Result<bool> {
		if self.driving.get() || self.raw.get().is_null() {
			return Ok(false);
		}
		let mut pending = 0;
		// SAFETY: `self.raw.get()` is this `AttachmentInner`'s non-null handle from `glowcap_loam_attach`, released
		// only by its teardown; `pending` is a local out-parameter the callee writes.
		let rc = unsafe { ffi::glowcap_loam_has_pending_work(self.raw.get(), &mut pending) };
		check(rc)?;
		Ok(pending != 0)
	}
	/// One pass advances the attachment once and starts every work it then
	/// offers, so read-ahead overlaps the read demand waits on. Each work
	/// runs as its own Host task that kicks the drain when it retires, so a
	/// pass never waits on storage and no caller's future holds the drive.
	fn progress(self: &Rc<Self>) -> Result<bool> {
		if self.raw.get().is_null() || self.driving.replace(true) {
			return Ok(false);
		}
		let _driving = Driving {
			active: &self.driving,
			changed: &self.progress_changed,
		};
		#[cfg(test)]
		if self.stuck.get() {
			return Err(Error::from_code(crate::sys::ERR_INTERNAL));
		}
		let mut advanced = 0;
		check(
			// SAFETY: `self.raw.get()` is this `AttachmentInner`'s non-null handle from `glowcap_loam_attach`, released
			// only by its teardown and `progress` returned early if it was null; `advanced` is a local out-parameter
			// the callee writes.
			unsafe { ffi::glowcap_loam_advance(self.raw.get(), &mut advanced) },
		)?;
		let mut progressed = advanced != 0;
		loop {
			let mut raw = core::ptr::null_mut();
			match check(
				// SAFETY: `self.raw.get()` is this `AttachmentInner`'s non-null handle from `glowcap_loam_attach`,
				// released only by its teardown and `progress` returned early if it was null; `raw` is an out-parameter
				// the callee fills with a work handle or leaves null.
				unsafe { ffi::glowcap_loam_next_work(self.raw.get(), 0, &mut raw) },
			) {
				Ok(()) if raw.is_null() => return Ok(progressed),
				Ok(()) => {
					progressed = true;
					work::start(Rc::clone(self), raw)?;
				}
				// A full worker frees a slot when one of this attachment's works
				// retires, and that retirement drives progress again.
				Err(error) if error.code() == crate::sys::WOULD_BLOCK && self.storage_jobs.get() != 0 => {
					return Ok(progressed);
				}
				Err(error) => return Err(error),
			}
		}
	}
}
/// Run one storage work as its own Host-owned task, so no caller's future
/// owns physical work. A retained observation that stops being polled would
/// otherwise hold the work and the attachment's drive. A failure the work's
/// completion could not hand to an operation goes on the Host's failure
/// list. A refused spawn drops `work`, whose custody retires the work as
/// unstarted.
fn spawn_work(host: &Rc<HostShared>, work: impl core::future::Future<Output = Result<()>> + 'static) -> Result<()> {
	let registration = host.start_owned_task()?;
	let owner = Rc::clone(host);
	if !crate::host::try_spawn_local(async move {
		let _registration = registration;
		if let Err(error) = work.await {
			owner.report_host_failure("host.storage", &error);
		}
	}) {
		return Err(Error::with_detail(
			crate::sys::ERR_INTERNAL,
			"Loam storage work requires a running LocalSet".into(),
		));
	}
	Ok(())
}
struct Driving<'a> {
	active: &'a Cell<bool>,
	changed: &'a tokio::sync::Notify,
}
impl Drop for Driving<'_> {
	fn drop(&mut self) {
		self.active.set(false);
		self.changed.notify_waiters();
	}
}
/// Registration changes allocate. Progress clones one immutable Rc inventory
/// and walks it without allocating a new list on each Host turn.
#[derive(Default)]
pub(crate) struct Registry {
	entries: RefCell<Rc<Vec<Weak<AttachmentInner>>>>,
}
impl Registry {
	fn register(&self, owner: &Rc<AttachmentInner>) {
		let mut entries = self.entries.borrow_mut();
		let entries = Rc::make_mut(&mut entries);
		entries.retain(|entry| entry.strong_count() != 0);
		entries.push(Rc::downgrade(owner));
	}
	/// Wait until no attachment has storage work in flight.
	pub(crate) async fn join_progress(&self) {
		let entries = Rc::clone(&self.entries.borrow());
		for owner in entries.iter().filter_map(Weak::upgrade) {
			owner.join_progress().await;
		}
	}
	/// Stop every attachment's collection ahead of a Host close that settles
	/// storage, so the close waits on one batch and never on a cycle.
	pub(crate) fn stop_collecting(&self) -> Result<()> {
		let entries = Rc::clone(&self.entries.borrow());
		for owner in entries.iter().filter_map(Weak::upgrade) {
			owner.stop_collecting()?;
		}
		Ok(())
	}
	/// Whether any attachment has storage work in flight.
	pub(crate) fn working(&self) -> bool {
		let entries = self.entries.borrow();
		let mut owners = entries.iter().filter_map(Weak::upgrade);
		owners.any(|owner| owner.storage_jobs.get() != 0)
	}
	pub(crate) fn close(&self) -> Result<()> {
		let entries = Rc::clone(&self.entries.borrow());
		for owner in entries.iter().filter_map(Weak::upgrade) {
			owner.try_close()?;
		}
		Ok(())
	}
	/// Whether any attachment is alive on this Host.
	#[cfg(not(target_arch = "wasm32"))]
	pub(crate) fn attached(&self) -> bool {
		self.entries.borrow().iter().any(|entry| entry.strong_count() != 0)
	}
	#[cfg(not(target_arch = "wasm32"))]
	pub(crate) fn pending(&self) -> Result<bool> {
		for owner in self.entries.borrow().iter().filter_map(Weak::upgrade) {
			if owner.pending()? {
				return Ok(true);
			}
		}
		Ok(false)
	}
	/// Advance every attachment and return whether any advanced. `failed` takes
	/// each one's own error.
	pub(crate) fn progress(&self, mut failed: impl FnMut(Error)) -> bool {
		let entries = Rc::clone(&self.entries.borrow());
		let mut progressed = false;
		for owner in entries.iter().filter_map(Weak::upgrade) {
			match owner.progress() {
				Ok(advanced) => progressed |= advanced,
				Err(error) => failed(error),
			}
		}
		progressed
	}
}
