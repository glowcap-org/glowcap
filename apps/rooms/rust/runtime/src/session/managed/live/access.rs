//! The accesses processes host under: reading one, and reviewing them all
//! when the session changes.
//!
//! The grant alone says whether an access is paused or ended, so the
//! session reads it and tells the table what it found: the one a reader's
//! request turns on before that request is applied, and every place's each
//! time the session changes.
use super::{Job, Owner, Process};
use glowcap::{Host, Ref, loam};
use rooms_application::{
	content::permissions::Permission,
	live::hosting::{Access, ProcessId},
};
use rooms_glowcap::client::{Deadline, Tasks, workspace::Workspace};
use std::rc::Weak;
use tokio::sync::oneshot;

/// What an access must allow for a process to host under it.
pub(in crate::session::managed) const PERMISSION: Permission = Permission::InteractWorkspace;

/// A place's access as it was read, or why it could not be.
pub(super) type Found = (ProcessId, Result<Access, String>);

impl<P: Tasks + Deadline + Clone + 'static> Owner<P> {
	/// The accesses to read before the head of the queue is applied: the one
	/// of the process that opened what a reader's request reaches, and
	/// every place's for a review.
	pub(super) fn to_read(&self) -> Vec<(ProcessId, Ref)> {
		let asked = self.asked.borrow();
		let table = self.table.borrow();
		let read = |(process, held): (ProcessId, &Process)| (process, held.source.clone());
		match asked.front() {
			Some(Job::Follow { reach, .. } | Job::Call { reach, .. }) => {
				table.opener(reach.object).map(read).into_iter().collect()
			}
			Some(Job::Review { .. }) => table.places().map(read).collect(),
			_ => Vec::new(),
		}
	}
	/// Ask for a review each time the session changes, from the first place
	/// on. A session that gave no access a place watches nothing. One that
	/// cannot start watching reports why once, and tries again when the
	/// owner next rests.
	pub(super) fn watch(&self) {
		let Some(state) = self.state.upgrade() else {
			return;
		};
		let reviewing = matches!(*self.reviewing.borrow(), Some(Ok(_)));
		if self.table.borrow().idle() || state.closing.get() || reviewing {
			return;
		}
		let this = self.this.clone();
		let named = ("live-access-review", "Hosted access review");
		let started = state
			.changes
			.sweeping(&state, named, move || Self::review(this.clone()));
		let failed = match started {
			Ok(started) => {
				*self.reviewing.borrow_mut() = Some(Ok(started));
				return;
			}
			Err(failed) => failed,
		};
		let why = failed.to_string();
		let told = self.reviewing.borrow_mut().replace(Err(why.clone()));
		if !matches!(told, Some(Err(told)) if told == why) {
			state
				.writer
				.report("watch the accesses live objects are hosted under", &failed);
		}
	}
	/// Queue a review and wait for it, while an access has a place. The
	/// failure is the first access that could not be read. A session that
	/// stopped hosting drops the request unanswered, for it has none to
	/// read.
	async fn review(this: Weak<Self>) -> Result<(), crate::Error> {
		let (answer, found) = oneshot::channel();
		match this.upgrade() {
			Some(owner) if !owner.table.borrow().idle() => owner.push(Job::Review { answer }),
			_ => return Ok(()),
		}
		found.await.unwrap_or(Ok(())).map_err(crate::Error::refused)
	}
}

/// Read an access this session gave. One that no longer allows hosting
/// has ended. An access that cannot be read is an error. The reader that
/// waited on it is refused with it, and a review reports it.
pub(super) async fn read<P: Deadline + Clone>(host: Host, platform: P, source: Ref) -> Result<Access, String> {
	let state = Workspace::local(host, platform, source).describe_access().await;
	Ok(match state.map_err(|error| error.to_string())?.view() {
		loam::UseDescription::Active(held)
			if held.effective.permissions().any(|allowed| allowed == PERMISSION.key()) =>
		{
			Access::Active
		}
		loam::UseDescription::Active(_) => Access::Ended,
		loam::UseDescription::Paused => Access::Paused,
		loam::UseDescription::Revoked | loam::UseDescription::OutOfScope => Access::Ended,
	})
}
