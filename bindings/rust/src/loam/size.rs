//! Where a Store stands against its size limit.
use super::{Attachment, Store, check, ffi};
use crate::Result;

/// The bytes a store held against its size limit at its last commit
/// ([`Store::size`]).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct StoreSize {
	/// The bytes the engine measured.
	pub used: u64,
	/// The size from which a write that adds data is refused with [`super::FULL`].
	pub soft: u64,
	/// The size nothing passes.
	pub limit: u64,
	/// Writes refused for room since the store opened.
	pub writes_refused: u64,
}

impl StoreSize {
	/// A write that adds data is refused. The store still reads, deletes,
	/// revokes and collects, and a collection or a delete gives it room.
	pub fn adds_refused(&self) -> bool {
		self.used >= self.soft
	}
}

impl Store {
	/// Where the last commit left the store against its size limit, or `None`
	/// until a commit of this opening has measured it. A browser store
	/// answers from its count since the origin's usage was last read, and
	/// `None` where the browser reports no quota and no capacity is set. It
	/// does no I/O.
	pub fn size(&self) -> Result<Option<StoreSize>> {
		self.inner.live()?;
		let (mut used, mut soft, mut limit, mut writes_refused) = (0, 0, 0, 0);
		// SAFETY: The live Store owns the handle and each local output lasts through the call.
		check(unsafe {
			ffi::glowcap_loam_store_size(self.inner.store, &mut used, &mut soft, &mut limit, &mut writes_refused)
		})?;
		Ok((limit != 0).then_some(StoreSize {
			used,
			soft,
			limit,
			writes_refused,
		}))
	}
}

impl Store {
	/// Set the engine's capacity while the store runs, larger or smaller. A
	/// capacity below what the store holds is refused with the minimum
	/// in the error's detail. Disk engines also require at least 1 MiB
	/// and a whole number of pages. A refused resize leaves the current
	/// capacity in place. A shrink that leaves a running collection less room than
	/// it has borrowed is refused until the collection finishes. A
	/// disk engine refuses `WouldBlock` while one of its transactions is
	/// open, so try again. [`Store::size`] reports the new limit from the
	/// next commit, and a disk store reopens with the capacity its engine
	/// value names.
	///
	/// A browser store has no file to fit, and its capacity is the
	/// application's own under the origin's quota. One below what the store
	/// holds is taken, and the store refuses adds until it has freed enough.
	/// It lasts until the store closes.
	pub fn resize(&self, capacity_bytes: usize) -> Result<()> {
		self.inner.live()?;
		#[cfg(not(target_arch = "wasm32"))]
		{
			let executor = &self.inner.executor;
			executor.check(executor.resize(capacity_bytes))
		}
		#[cfg(target_arch = "wasm32")]
		self.inner.backend.set_capacity(self.inner.store, capacity_bytes as u64)
	}

	/// The least capacity [`Store::resize`] takes now. A disk store must fit
	/// its file. A browser store can shrink below current usage. Both must
	/// cover any space a collection has borrowed. A browser store returns
	/// [`super::WOULD_BLOCK`] while a write awaits settlement or the minimum
	/// exceeds the available quota or the size a caller can specify.
	pub fn least_capacity(&self) -> Result<usize> {
		self.inner.live()?;
		#[cfg(not(target_arch = "wasm32"))]
		{
			let executor = &self.inner.executor;
			let mut least = 0;
			executor.check(executor.least_capacity(&mut least))?;
			Ok(least)
		}
		#[cfg(target_arch = "wasm32")]
		self.inner.backend.least_capacity(self.inner.store)
	}
}

impl Attachment {
	/// Wait until this attachment owes its store no work: nothing is with the
	/// engine and no collection step is due. A store refused for room collects
	/// on its own, and this waits for that collection to finish.
	pub async fn settled(&self) -> Result<()> {
		let owner = self.inner()?;
		loop {
			owner.join_progress().await;
			if !owner.pending()? {
				return Ok(());
			}
			owner.drive().await?;
		}
	}
}
