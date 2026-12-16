//! The handle a directory or conversation keeps on its membership worker:
//! readiness, retry, and how the worker's retirement ends.
use super::{Budget, Result, retirement};
use crate::Error;
use rooms_glowcap::client::Tasks;
use std::{cell::Cell, rc::Rc};
use tokio::sync::watch;

/// Keep this owner alongside the directory or conversation it realizes.
/// Readiness observers may be cancelled independently. A failed stage retains
/// its original request until retry or close. It cannot acquire newer intent.
pub struct Membership<P: Tasks> {
	pub(super) _budget: Rc<Budget<P>>,
	pub(super) stop: watch::Sender<bool>,
	pub(super) retry: watch::Sender<u64>,
	pub(super) ready: watch::Sender<Option<Result<()>>>,
	pub(super) ended: watch::Sender<Option<Result<()>>>,
	pub(super) active: Rc<Cell<bool>>,
	pub(super) retirement: std::rc::Weak<retirement::Owner>,
}
impl<P: Tasks> Membership<P> {
	pub(in crate::session::managed) fn retry_retirement(&self) -> bool {
		if self.active.get() && matches!(*self.ended.borrow(), Some(Err(_))) {
			self.request_close();
			true
		} else {
			false
		}
	}
	pub(in crate::session::managed) fn retry_signal(&self) -> watch::Sender<u64> {
		self.retry.clone()
	}
	pub fn is_active(&self) -> bool {
		self.active.get()
	}
	pub fn status(&self) -> Option<Result<()>> {
		match self.ended.borrow().as_ref() {
			Some(Ok(())) => None,
			Some(Err(error)) => Some(Err(error.clone())),
			None => self.ready.borrow().clone(),
		}
	}
	pub(in crate::session::managed) fn retirement_status(&self) -> Option<Result<()>> {
		self.ended.borrow().clone()
	}
	pub async fn ready(&self) -> Result<()> {
		// Retry may clear a startup failure while this worker is already
		// retiring. Its completion is an independent readiness barrier: no
		// sender will publish another ready value after cleanup finishes.
		tokio::select! {
			biased;
			ended = self.ended() => ended.and(Err(Error::closed("Membership worker has retired"))),
			ready = outcome(self.ready.subscribe()) => ready,
		}
	}
	/// Retry the retained stage, including an acquisition with a lost reply.
	/// A committed effect is observed, never sent as a fresh command. An
	/// admission whose outcome is unknown has given up its receipt, and the
	/// retry sends a fresh admission.
	pub fn retry(&self) {
		if self.ended.borrow().is_some() || *self.stop.borrow() {
			return;
		}
		if !matches!(&*self.ready.borrow(), Some(Ok(()))) {
			self.ready.send_replace(None);
		}
		self.retry
			.send_modify(|generation| *generation = generation.wrapping_add(1));
	}
	pub async fn ended(&self) -> Result<()> {
		outcome(self.ended.subscribe()).await
	}
	pub async fn close(&mut self) -> Result<()> {
		self.request_close();
		self.ended().await
	}
	/// Start retiring this membership without waiting for it, as the
	/// session's leaving set does. A removed row's retirement also leaves a
	/// room seat its unconfirmed join may hold. A failed leave tries again on
	/// its own with backoff. `ended` hears how each attempt ends.
	pub(in crate::session::managed) fn retire(&self, retired: crate::session::managed::Retired) {
		if let Some(owner) = self.retirement.upgrade() {
			owner.retire(retired);
		}
		self.request_close();
	}
	/// Give up this membership's leave, as its place came back or the person
	/// dismissed it (`retirement::Owner::withdraw`).
	pub(in crate::session::managed) fn withdraw(&self) {
		if let Some(owner) = self.retirement.upgrade() {
			owner.withdraw();
		}
		self.request_close();
	}
	/// A view of how this membership's retirement ends, current as of now.
	pub(in crate::session::managed) fn ending(&self) -> watch::Receiver<Option<Result<()>>> {
		self.ended.subscribe()
	}
	/// A worker whose cleanup failed tries it again. One that has ended keeps
	/// its result while its task gives up a pending receipt.
	pub(in crate::session::managed) fn request_close(&self) {
		if self.active.get() && matches!(*self.ended.borrow(), Some(Err(_)) | None) {
			self.ended.send_replace(None);
		}
		self.stop.send_replace(true);
	}
}
impl<P: Tasks> Drop for Membership<P> {
	fn drop(&mut self) {
		self.stop.send_replace(true);
	}
}
pub(super) async fn outcome(mut state: watch::Receiver<Option<Result<()>>>) -> Result<()> {
	loop {
		if let Some(result) = state.borrow_and_update().clone() {
			return result;
		}
		state
			.changed()
			.await
			.map_err(|_| Error::closed("Membership worker lost its close barrier"))?;
	}
}
