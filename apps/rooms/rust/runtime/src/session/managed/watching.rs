//! One held workspace observation drives membership realization without polling.
//! The session retains the actual task through exact cancellation and retry.
use crate::Error;
type Result<T> = core::result::Result<T, Error>;
use super::{Membership, MembershipReceiver, MembershipReport, MembershipTarget, Memberships, Session, supervision};
use glowcap::{ObservationState, Ref};
use rooms_glowcap::client::{
	Deadline, Tasks,
	access::ObservationRequest,
	workspace::{Workspace, WorkspaceFollower},
};
use std::rc::Weak;
mod discovery;

/// One scalar request generation and wake per session. Lost viewer events
/// require fresh upstream snapshots, while membership and exact source custody
/// stay with their existing owners. No snapshot or capability is copied here.
#[derive(Default)]
pub(super) struct Refresh {
	generation: std::cell::Cell<u64>,
	wake: tokio::sync::Notify,
	recovering: std::cell::Cell<bool>,
	recovery_generation: std::cell::Cell<u64>,
	retries: std::cell::RefCell<Vec<String>>,
}
impl Refresh {
	/// Ask the membership worker of row `id` to retry after it failed. The
	/// loop hands the request to that one worker on its next pass: a refused
	/// start starts again, a failed worker retries in place, and a worker that
	/// has not failed ignores it.
	pub(super) fn retry(&self, id: &str) -> Result<()> {
		let mut retries = self.retries.borrow_mut();
		if !retries.iter().any(|held| held == id) {
			use rooms_application::content::session::workspace::{MAX_CONVERSATIONS, MAX_DIRECTORIES};
			if retries.len() == MAX_CONVERSATIONS + MAX_DIRECTORIES {
				return Err(Error::exhausted("membership retries exceed the workspace row bound"));
			}
			retries.push(id.to_owned());
		}
		drop(retries);
		self.wake.notify_one();
		Ok(())
	}
	pub(super) fn recover(&self) {
		self.recovery_generation
			.set(self.recovery_generation.get().wrapping_add(1));
		self.recovering.set(true);
		self.wake.notify_one();
	}
	pub(super) fn request(&self) -> Result<()> {
		let next = self
			.generation
			.get()
			.checked_add(1)
			.ok_or_else(|| Error::exhausted("discovery refresh identity exhausted"))?;
		self.generation.set(next);
		self.wake.notify_one();
		Ok(())
	}
}

/// A view onto the session-owned observation worker. Abandoning readiness or
/// dropping this view requests retirement. Actual cleanup stays at the session.
pub struct WorkspaceActivity<P: Tasks>(Membership<P>);
impl<P: Tasks> WorkspaceActivity<P> {
	pub fn is_active(&self) -> bool {
		self.0.is_active()
	}
	pub fn status(&self) -> Option<Result<()>> {
		self.0.status()
	}
	pub async fn ready(&self) -> Result<()> {
		self.0.ready().await
	}
	pub fn retry(&self) {
		self.0.retry();
	}
	pub async fn close(&mut self) -> Result<()> {
		self.0.close().await
	}
}
impl<P: Tasks + Deadline + crate::clock::Clock + Clone + 'static> Session<P> {
	/// Observe the supplied held use endpoint. Rows still restore and execute
	/// only through their saved initiating sources, never this observer or root.
	/// One fixed observation/cursor and one bounded verified snapshot serve the
	/// whole workspace. The session admits at most one such owner at a time.
	pub fn supervise_workspace<E: crate::entropy::Entropy + 'static>(
		&self,
		source: &Ref,
		locator: &str,
		entropy: E,
		kinds: super::MembershipKinds,
		receive: impl FnMut(&MembershipTarget) -> MembershipReceiver + 'static,
		report: impl FnMut(Result<&MembershipReport>) + 'static,
	) -> Result<WorkspaceActivity<P>> {
		if self.state.closing.get() {
			return Err(Error::closed("Session is closing"));
		}
		if locator.len() > 16384 {
			return Err(Error::invalid("Workspace locator exceeds its bound"));
		}
		let id = "workspace-observation";
		if self.state.workspace_observers.contains(id) {
			return Err(Error::busy("Workspace realization is already active"));
		}
		let session = std::rc::Rc::downgrade(&self.state);
		let workspace = Workspace::local(
			self.state.writer.host.clone(),
			self.state.platform.clone(),
			source.clone(),
		);
		let locator = locator.to_owned();
		let refresh = self.state.discovery_refresh.clone();
		// Cold restoration can fail before a connection exists to report loss.
		// Drive the same bounded recovery until initial realization succeeds.
		refresh.recover();
		let platform = self.state.platform.clone();
		Ok(WorkspaceActivity(supervision::spawn(
			&self.state.platform,
			&self.state.workspace_observers,
			id.into(),
			None,
			move |signals| async move {
				let mut worker = Worker {
					session,
					platform,
					workspace,
					locator,
					entropy,
					receive,
					report,
					signals,
					memberships: Memberships::with_kinds(kinds),
					discover: kinds.discovery,
					discovery: discovery::Discoveries::default(),
					watch: Watch::Idle,
					refresh,
					refreshed: 0,
					recovery_delay: 200,
				};
				let mut stopping = worker.signals.stopping.clone();
				tokio::select! {
					biased;
					_ = stopping.changed() => {},
					_ = worker.run() => {},
				}
				if worker.signals.ready.borrow().is_none() {
					worker.signals.ready.send_replace(Some(Err(Error::closed(
						"Workspace realization closed before readiness",
					))));
				}
				loop {
					worker.signals.stopping.borrow_and_update();
					worker.signals.retrying.borrow_and_update();
					let result = worker.cleanup().await;
					if result.is_ok() {
						return result;
					}
					worker.signals.finished.send_replace(Some(result));
					// Both observation and membership failures retain their exact
					// cleanup custody. No failed barrier spins or closes storage.
					tokio::select! {
						_ = worker.signals.stopping.changed() => {},
						_ = worker.signals.retrying.changed() => {},
					}
				}
			},
		)))
	}
}
struct Worker<P: Tasks + Deadline + Clone + 'static, E, F, R> {
	session: Weak<super::State<P>>,
	platform: P,
	workspace: Workspace<P>,
	locator: String,
	entropy: E,
	receive: F,
	report: R,
	signals: supervision::Signals,
	memberships: Memberships<P>,
	discovery: discovery::Discoveries<P>,
	discover: bool,
	watch: Watch<P>,
	refresh: std::rc::Rc<Refresh>,
	refreshed: u64,
	recovery_delay: u64,
}
/// Keep the exact request until registration succeeds, even if shutdown
/// interrupts admission. The driver then owns the receive and cancellation.
enum Watch<P: Deadline + 'static> {
	Idle,
	Requested(Box<ObservationRequest>),
	Active(Box<WorkspaceFollower<P>>),
}

const MAX_AGE_MS: u64 = 30_000;
impl<P, E, F, R> Worker<P, E, F, R>
where
	P: Tasks + Deadline + crate::clock::Clock + Clone + 'static,
	E: crate::entropy::Entropy,
	F: FnMut(&MembershipTarget) -> MembershipReceiver,
	R: FnMut(Result<&MembershipReport>),
{
	async fn register(&mut self) -> Result<()> {
		if let Watch::Requested(request) = &self.watch {
			let source = self.workspace.clone().snapshots(request).await?;
			self.watch = Watch::Active(Box::new(source.follow()));
		}
		Ok(())
	}
	async fn start(&mut self) -> Result<()> {
		if matches!(self.watch, Watch::Idle) {
			let sequence = self.workspace.mutation_sequence().await?;
			let mut identity = [0; 16];
			self.entropy
				.fill(&mut identity)
				.map_err(|error| Error::platform_message(error.to_string()))?;
			self.watch = Watch::Requested(Box::new(ObservationRequest::new_live(sequence, identity)?));
		}
		self.register().await
	}
	async fn run(&mut self) {
		while let Err(failure) = self.start().await {
			self.fail(failure);
			self.retry().await;
		}
		let mut retry_ms = 25;
		while let Watch::Active(observer) = &mut self.watch {
			// A successful reconciliation covers only the previous sample.
			self.signals.ready.send_if_modified(|ready| {
				if matches!(ready, Some(Ok(()))) {
					*ready = None;
					return true;
				}
				false
			});
			let started = self.platform.monotonic_millis();
			let snapshot = match observer.refresh().await {
				Ok(Some(snapshot)) if observer.state(MAX_AGE_MS) == ObservationState::Current => snapshot,
				Ok(_) => {
					// Pace competing reads on the executor clock. No request
					// is in flight, and shutdown can interrupt this sleep.
					let next = self.platform.now() + std::time::Duration::from_millis(retry_ms);
					self.platform.sleep_until(next).await;
					retry_ms = (retry_ms * 2).min(1_000);
					continue;
				}
				Err(failure) => {
					let denied = observer.state(MAX_AGE_MS) == ObservationState::Unavailable;
					self.fail(Error::from(failure));
					if denied {
						self.changed(false).await;
					} else {
						self.retry().await;
					}
					continue;
				}
			};
			retry_ms = 25;
			// A person's retry starts before the sample, so the report shows
			// that membership under way while reconciliation waits on its
			// outcome.
			let mut retried = false;
			for id in self.refresh.retries.take() {
				self.discovery.retry(&id);
				retried |= self.memberships.retry(&id);
			}
			// Report known losses before waiting on restoration. Otherwise an
			// unavailable directory can hide a sibling's connection failure.
			let mut status = MembershipReport::default();
			self.discovery.append_status(&snapshot.intent, &mut status);
			self.memberships.append_status(&snapshot.intent, &mut status);
			if retried || !status.failures.is_empty() {
				(self.report)(Ok(&status));
			}
			let recovery_generation = self.refresh.recovery_generation.get();
			let generation = self.refresh.generation.get();
			if self.discover && generation != self.refreshed {
				// Join every previous callback and exact UNWATCH before creating
				// replacement observers. Their WATCH snapshots cover the gap;
				// old queued notifications cannot overwrite the new snapshot.
				if let Err(failure) = self.discovery.close().await {
					self.fail(failure);
					self.retry().await;
					continue;
				}
				self.refreshed = generation;
			}
			// A workspace change can retire a row while its effect is
			// pending. Interrupt only this reconciliation observer; the
			// registry retains every inserted worker and exact request.
			let Some(state) = self.session.upgrade() else {
				self.fail(Error::closed("Workspace session owner has closed"));
				return;
			};
			let session = Session { state };
			if observer.state(MAX_AGE_MS) != ObservationState::Current {
				continue;
			}
			let remaining = MAX_AGE_MS.saturating_sub(self.platform.monotonic_millis().saturating_sub(started));
			let outcome = tokio::select! {
				biased;
				_ = self.refresh.wake.notified() => None,
				_ = self.platform.within(remaining, std::future::pending::<()>()) => None,
				change = observer.wait_for_change() => {
					if let Err(error) = change {
						self.fail(Error::from(error));
						self.retry().await;
					}
					None
				},
				report = async {
					let mut report = if self.discover { self.discovery.reconcile(&session, &snapshot.intent, &mut self.receive).await }
					else { MembershipReport::default() };
					let members = self.memberships.reconcile(&session, &snapshot.intent, &self.locator, &mut self.entropy, &mut self.receive).await;
					report.ready += members.ready;
					report.failures.extend(members.failures);
					report
				} => Some(report),
			};
			let Some(report) = outcome else { continue };
			// A row can change before its notice arrives, and a worker started
			// from the row before is refused for it. That failure says nothing
			// about the row now, so read the rows again instead of reporting it.
			if !report.failures.is_empty()
				&& let Ok(now) = self.workspace.snapshot().await
				&& (self.discovery.outrun(&snapshot.intent, &now.intent, &report)
					|| self.memberships.outrun(&snapshot.intent, &now.intent, &report))
			{
				continue;
			}
			// A single poll of reconciliation can itself cross the deadline.
			// Do not publish readiness until the source confirms the view again.
			let Watch::Active(current) = &self.watch else { return };
			if current.state(MAX_AGE_MS) != ObservationState::Current {
				continue;
			}
			self.signals.ready.send_replace(Some(match report.failures.first() {
				Some((_, failure)) => Err(failure.clone()),
				None => Ok(()),
			}));
			(self.report)(Ok(&report));
			// A standing refusal holds no timer: an explicit retry or a
			// changed row wakes this loop itself.
			let settled = report
				.failures
				.iter()
				.all(|(_, failure)| super::coordination::stands(failure));
			if settled && recovery_generation == self.refresh.recovery_generation.get() {
				self.refresh.recovering.set(false);
				self.recovery_delay = 200;
			}
			self.changed(true).await;
		}
	}
	fn fail(&mut self, failure: crate::Error) {
		self.signals.ready.send_replace(Some(Err(failure.clone())));
		(self.report)(Err(failure));
	}
	async fn retry(&mut self) {
		if self.signals.retrying.changed().await.is_ok() {
			self.memberships.retry_failed();
			self.discovery.retry_failed();
		}
	}
	async fn changed(&mut self, allow_recovery: bool) {
		let Watch::Active(observer) = &mut self.watch else {
			return;
		};
		let result = tokio::select! {
			biased;
			_ = self.refresh.wake.notified() => return,
			result = self.signals.retrying.changed() => {
				if result.is_ok() { self.memberships.retry_failed(); self.discovery.retry_failed(); }
				return;
			},
			_ = self.platform.within(self.recovery_delay, std::future::pending::<()>()), if allow_recovery && self.refresh.recovering.get() => {
				self.recovery_delay = (self.recovery_delay * 2).min(5_000);
				return;
			},
			result = observer.wait_for_change() => result,
		};
		if let Err(error) = result {
			self.fail(Error::from(error));
			self.retry().await;
		}
	}
	async fn cleanup(&mut self) -> Result<()> {
		let members = self.memberships.close().await;
		let discovery = self.discovery.close().await;
		let members = match members {
			Ok(()) => discovery,
			Err(error) => Err(crate::cleanup::failed(error, discovery)),
		};
		let observation = async {
			self.register().await?;
			if let Watch::Active(observer) = &mut self.watch {
				observer.cancel().await?;
				self.watch = Watch::Idle;
			}
			Ok(())
		}
		.await;
		match members {
			Ok(()) => observation,
			Err(failure) => Err(crate::cleanup::failed(failure, observation)),
		}
	}
}
