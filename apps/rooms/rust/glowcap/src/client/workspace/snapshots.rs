//! One read and its exact receiver. Only the issuer can confirm continuity.
//! The actor observer owns publication order and age. The session owns retries.
use super::{AddressedSnapshot, Deadline, Error, Snapshot, Workspace, loam, requirements};
use crate::client::access::{Observation, ObservationRequest, ObservationState, PendingReceive};
use glowcap::{ObservationEvidence, ObservationState as State, Observer};
use loam::{ObservationCursor, ObservedDescription, UseDescription};
use rooms_application::session::verbs::Method;
use std::{cell::RefCell, rc::Rc};

pub struct WorkspaceSnapshots<D> {
	workspace: Workspace<D>,
	observation: Observation<D>,
	observer: RefCell<Observer>,
}

pub struct WorkspaceFollower<D> {
	source: WorkspaceSnapshots<D>,
	next: Start<Rc<Snapshot>>,
	pending: PendingReceive,
}

impl<D: Deadline + Clone + 'static> Workspace<D> {
	pub async fn snapshots(self, request: &ObservationRequest) -> Result<WorkspaceSnapshots<D>, Error> {
		let observation = self.observe(request).await?;
		Ok(WorkspaceSnapshots {
			workspace: self,
			observation,
			observer: RefCell::default(),
		})
	}
}

pub enum Sample<T, P> {
	Current(P, T),
	Unavailable(P, Error),
	Stale(ObservationCursor),
}

enum Start<T> {
	Open,
	Received(ObservationCursor),
	Wake(ObservationState),
	// A denied cursor can park, but has no value to renew.
	Renew(ObservationCursor, Option<T>),
}

fn access(source: ObservedDescription<'_>, method: Method) -> Result<(), Error> {
	match source {
		ObservedDescription::Use(UseDescription::Active(grant))
			if requirements::method(method).is_some_and(|required| {
				required
					.workspace
					.iter()
					.all(|permission| grant.effective.permissions().any(|key| key == permission.key()))
			}) =>
		{
			Ok(())
		}
		ObservedDescription::Use(UseDescription::Paused) => {
			Err(Error::RefusedObservation("Workspace access is paused".into()))
		}
		ObservedDescription::Use(UseDescription::Revoked) => {
			Err(Error::RefusedObservation("Workspace access was revoked".into()))
		}
		_ => Err(Error::RefusedObservation("Workspace access is unavailable".into())),
	}
}

impl<D: Deadline> WorkspaceSnapshots<D> {
	pub fn observation(&self) -> &Observation<D> {
		&self.observation
	}

	pub fn follow(self) -> WorkspaceFollower<D> {
		WorkspaceFollower {
			source: self,
			next: Start::Open,
			pending: PendingReceive::default(),
		}
	}

	fn now(&self) -> u64 {
		self.workspace.caller.platform().monotonic_millis()
	}

	/// The page has either just received this cursor or is opening a link.
	pub async fn addressed(
		&self,
		cursor: Option<ObservationCursor>,
	) -> Result<Sample<AddressedSnapshot, ObservationState>, Error> {
		let start = cursor.map_or(Start::Open, Start::Received);
		self.sample(
			Method::AddressedSnapshot,
			start,
			|reply, _| reply,
			async || self.workspace.addressed_snapshot().await,
		)
		.await
	}

	/// A completed receive supplies the starting cursor. A quiet renewal
	/// needs one poll. A changed value always needs a poll after the read.
	async fn sample<T, P>(
		&self,
		method: Method,
		start: Start<T>,
		// The page projects the source. A follower needs only the cursor
		// already borrowed during authorization.
		position: impl Fn(ObservationState, ObservationCursor) -> P,
		read: impl AsyncFnOnce() -> Result<T, Error>,
	) -> Result<Sample<T, P>, Error> {
		let ticket = self
			.observer
			.borrow_mut()
			.begin(self.now())
			.ok_or_else(|| Error::RefusedObservation("Workspace observer closed".into()))?;
		// Reading a description validates the whole policy. Borrow it once
		// per position, before moving the reply or awaiting another call.
		let settle = |reply: ObservationState, cursor, changed, resync, value: Result<T, Error>| {
			let evidence = ObservationEvidence {
				available: value.is_ok(),
				changed,
				resync,
			};
			Ok(match (self.observer.borrow_mut().finish(ticket, evidence), value) {
				(State::Current, Ok(value)) => Sample::Current(position(reply, cursor), value),
				(State::Unavailable, Err(error)) => Sample::Unavailable(position(reply, cursor), error),
				_ => Sample::Stale(cursor),
			})
		};
		let read_at = async |before: ObservationCursor| {
			let value = read().await;
			let after = self.observation.poll(Some(&before)).await?;
			let view = after.view();
			let cursor = *view.cursor;
			let changed = view.changed || cursor != before;
			let resync = view.resync;
			let authorized = match access(view.source, method) {
				Ok(()) => Ok(value?),
				Err(denied) => Err(denied),
			};
			settle(after, cursor, changed, resync, authorized)
		};
		let (first, cached) = match start {
			Start::Received(cursor) => return read_at(cursor).await,
			Start::Open => (self.observation.poll(None).await?, None),
			Start::Wake(reply) => (reply, None),
			Start::Renew(cursor, value) => (self.observation.poll(Some(&cursor)).await?, value.map(|v| (cursor, v))),
		};
		let view = first.view();
		let cursor = *view.cursor;
		if let Err(error) = access(view.source, method) {
			return settle(first, cursor, false, false, Err(error));
		}
		if let Some((previous, value)) = cached
			&& previous == cursor
			&& !view.changed
			&& !view.resync
		{
			return settle(first, cursor, false, false, Ok(value));
		}
		drop(first);
		read_at(cursor).await
	}
}

impl<D: Deadline + 'static> WorkspaceFollower<D> {
	pub fn state(&self, max_age_ms: u64) -> State {
		self.source.observer.borrow().state(self.source.now(), max_age_ms)
	}

	pub async fn refresh(&mut self) -> Result<Option<Rc<Snapshot>>, Error> {
		let source = &self.source;
		let start = std::mem::replace(&mut self.next, Start::Open);
		let result = source
			.sample(
				Method::Snapshot,
				start,
				|_, cursor| cursor,
				async || source.workspace.snapshot().await.map(Rc::new),
			)
			.await?;
		match result {
			Sample::Current(cursor, snapshot) => {
				self.next = Start::Renew(cursor, Some(snapshot.clone()));
				Ok(Some(snapshot))
			}
			Sample::Unavailable(cursor, error) => {
				self.next = Start::Renew(cursor, None);
				Err(error)
			}
			Sample::Stale(cursor) => {
				// This poll already supplies the starting position for the next read.
				self.next = Start::Received(cursor);
				Ok(None)
			}
		}
	}

	pub async fn wait_for_change(&mut self) -> Result<(), Error> {
		let Start::Renew(cursor, _) = &self.next else {
			return Ok(());
		};
		let reply = self.pending.next(&self.source.observation, cursor).await;
		self.source.observer.borrow_mut().invalidate();
		match reply {
			Ok(reply) => {
				self.next = Start::Wake(reply);
				Ok(())
			}
			Err(error) => {
				self.next = Start::Open;
				Err(error)
			}
		}
	}

	pub async fn cancel(&mut self) -> Result<(), Error> {
		self.source.observer.borrow_mut().close();
		self.next = Start::Open;
		self.source.observation.cancel().await?;
		self.pending.drain().await;
		Ok(())
	}
}
