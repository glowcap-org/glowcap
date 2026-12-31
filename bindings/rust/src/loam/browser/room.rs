//! What bounds a browser store's size: the origin's quota and the capacity
//! the application sets. The store counts its own writes between
//! measurements of the origin.
use super::{Storage, js_error, js_estimate, settled};
use crate::loam::{check, invalid};
use crate::{Result, sys::loam as ffi};
use js_sys::Array;
use std::cell::Cell;

/// What bounds the store's size. The store counts its own writes between
/// measurements, and the origin's usage is the authority it is corrected to.
pub(super) struct Room {
	/// The origin's quota at the last measurement.
	quota: Cell<u64>,
	/// The capacity the application set with [`Store::resize`].
	capacity: Cell<u64>,
	/// The usage the store was last told.
	reported: Cell<u64>,
}
impl Default for Room {
	fn default() -> Self {
		Self {
			quota: Cell::new(u64::MAX),
			capacity: Cell::new(u64::MAX),
			reported: Cell::new(0),
		}
	}
}
impl Storage {
	/// Tell the store its storage holds `used` bytes under the smaller of the
	/// origin's quota and the application's capacity. With neither known the
	/// store keeps no size limit.
	fn report(&self, store: *mut ffi::GlowcapLoamStore, used: u64) -> Result<()> {
		let quota = self.room.quota.get();
		let max = quota.min(self.room.capacity.get());
		if max == u64::MAX {
			return Ok(());
		}
		let storage = if quota == u64::MAX { 0 } else { quota };
		// SAFETY: The caller holds the live portable Store this storage serves.
		check(unsafe { ffi::glowcap_loam_store_report_size(store, used, max, storage) })?;
		self.room.reported.set(used);
		Ok(())
	}
	/// Read the origin's usage and quota and report them to the store. A
	/// browser that does not say leaves the application's capacity alone.
	async fn measure(&self, store: *mut ffi::GlowcapLoamStore) -> Result<()> {
		self.statistics.borrow_mut().count_js_call();
		let figures = settled(&self.statistics, js_estimate().map_err(js_error)?)
			.await
			.map_err(js_error)?;
		if figures.is_null() {
			return Ok(());
		}
		let figures = Array::from(&figures);
		let (Some(used), Some(quota)) = (figures.get(0).as_f64(), figures.get(1).as_f64()) else {
			return Err(invalid("invalid browser storage estimate"));
		};
		self.room.quota.set(quota as u64);
		self.report(store, used as u64)
	}
	/// `measure`, where the caller has no one to refuse. The store keeps the
	/// limit it had, and a collection that holds the limits still tries again
	/// at the next measurement.
	pub(super) async fn remeasure(&self, store: *mut ffi::GlowcapLoamStore) {
		if let Err(error) = self.measure(store).await
			&& error.code != crate::sys::WOULD_BLOCK
		{
			crate::record_runtime_failure(crate::FailureLayer::Binding, "loam-browser.measure", error);
		}
	}
	/// Measure again after a write when the store's own count has moved a
	/// sixty-fourth of its limit from the last measurement, when it refuses
	/// adds, or when the database `refused` the write for room. The count
	/// credits nothing a write removes, so this is how freed room is seen.
	pub(super) async fn measure_after_write(&self, store: *mut ffi::GlowcapLoamStore, refused: bool) {
		let (mut used, mut soft, mut limit, mut writes_refused) = (0, 0, 0, 0);
		// SAFETY: The caller holds the live Store and each local output lasts through the call.
		let read = check(unsafe {
			ffi::glowcap_loam_store_size(store, &mut used, &mut soft, &mut limit, &mut writes_refused)
		});
		if read.is_err()
			|| !(refused || (limit != 0 && (used >= soft || used.abs_diff(self.room.reported.get()) >= limit / 64)))
		{
			return;
		}
		self.remeasure(store).await;
	}
	/// The core knows the collection's loan. The browser knows the quota.
	pub(in crate::loam) fn least_capacity(&self, store: *mut ffi::GlowcapLoamStore) -> Result<usize> {
		let mut least = 0;
		// SAFETY: The live Store owns the handle and the output lasts through the call.
		check(unsafe { ffi::glowcap_loam_store_least_capacity(store, &mut least) })?;
		if least <= self.room.quota.get()
			&& let Ok(bytes) = usize::try_from(least)
		{
			return Ok(bytes);
		}
		Err(crate::Error::with_detail(
			crate::sys::WOULD_BLOCK,
			"no browser capacity can cover the store's current minimum".into(),
		))
	}
	/// Take the application's capacity and report it with the usage the
	/// store counts now. A refusal leaves the capacity it had.
	pub(in crate::loam) fn set_capacity(&self, store: *mut ffi::GlowcapLoamStore, capacity: u64) -> Result<()> {
		let (mut used, mut soft, mut limit, mut writes_refused) = (0, 0, 0, 0);
		// SAFETY: The caller holds the live Store and each local output lasts through the call.
		check(unsafe { ffi::glowcap_loam_store_size(store, &mut used, &mut soft, &mut limit, &mut writes_refused) })?;
		let previous = self.room.capacity.replace(capacity);
		self.report(store, used)
			.inspect_err(|_| self.room.capacity.set(previous))
	}
}
