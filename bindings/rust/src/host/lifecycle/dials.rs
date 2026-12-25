//! Ticketed DIAL worker, terminal observer, and physical retirement.
use super::*;

/// The worker owns the connector. The observer joins it and projects any
/// panic from polling or destroying the future through the Host.
pub(in crate::host) struct DialTask {
	worker: tokio::task::AbortHandle,
	observer: Option<JoinHandle<()>>,
	session: Option<Rc<SessionShared>>,
	// Native admits one Session per route. A connector may submit other
	// realized channels to that route, and each refusal still owns a close.
	unadmitted: Vec<UnadmittedDialRetirement>,
}

struct UnadmittedDialRetirement {
	task: JoinHandle<()>,
	outcome: Rc<RefCell<Option<Result<()>>>>,
}

struct DialTaskRegistration {
	host: Weak<HostShared>,
	attempt: (u64, usize),
	_owned: OwnedTaskRegistration,
}

impl Drop for DialTaskRegistration {
	fn drop(&mut self) {
		if let Some(host) = self.host.upgrade() {
			host.dial_tasks.borrow_mut().remove(&self.attempt);
		}
	}
}

async fn close_dial_session(session: Rc<SessionShared>) -> Result<()> {
	session.close_transport();
	crate::Session::view(session).closed().await
}

impl HostShared {
	/// The attempt owns its Session until the core accepts the dial report.
	pub(crate) fn track_dial_session(&self, attempt: (u64, usize), session: &Rc<SessionShared>) -> Result<()> {
		let mut tasks = self.dial_tasks.borrow_mut();
		if let Some(task) = tasks.get_mut(&attempt)
			&& task.session.as_ref().is_none_or(|previous| previous.released.get())
		{
			task.session = Some(Rc::clone(session));
			return Ok(());
		}
		Err(Error::with_detail(
			sys::ERR_INTERNAL,
			"pending dial cannot track its session".into(),
		))
	}

	/// A refused mint still owns a channel. The worker observes its close
	/// reply, while the observer holds the task if the worker is interrupted.
	pub(crate) async fn close_unadmitted_dial_channel(
		self: &Rc<Self>,
		attempt: (u64, usize),
		channel: crate::Channel,
	) -> Result<()> {
		let tracked = {
			let mut tasks = self.dial_tasks.borrow_mut();
			if let Some(task) = tasks.get_mut(&attempt) {
				let (complete, finished) = oneshot::channel();
				let outcome = Rc::new(RefCell::new(None));
				let observed = Rc::clone(&outcome);
				let close = tokio::task::spawn_local(async move {
					let result = channel.close().await.map_err(crate::session_shared::io_err);
					*observed.borrow_mut() = Some(result);
					let _ = complete.send(());
				});
				task.unadmitted.push(UnadmittedDialRetirement {
					task: close,
					outcome: Rc::clone(&outcome),
				});
				Ok((finished, outcome))
			} else {
				Err(channel)
			}
		};
		let (finished, outcome) = match tracked {
			Ok(tracked) => tracked,
			Err(channel) => return channel.close().await.map_err(crate::session_shared::io_err),
		};
		finished
			.await
			.map_err(|_| Error::with_detail(sys::ERR_INTERNAL, "unadmitted dial retirement lost its result".into()))?;
		if let Some(task) = self.dial_tasks.borrow_mut().get_mut(&attempt) {
			task.unadmitted
				.retain(|retirement| !Rc::ptr_eq(&retirement.outcome, &outcome));
		}
		// When a connector moved its `DialOrigin` into a task that outlived the
		// dial, the Host's retirement join may have taken the outcome and reports it.
		outcome.borrow_mut().take().unwrap_or(Ok(()))
	}

	pub(crate) fn forget_dial_session(&self, attempt: (u64, usize)) {
		if let Some(task) = self.dial_tasks.borrow_mut().get_mut(&attempt) {
			task.session = None;
		}
	}

	/// The worker may fail after creating a Session without returning it.
	/// Keep the observer's view installed while waiting for physical close.
	pub(crate) async fn close_failed_dial_session(&self, attempt: (u64, usize)) {
		let session = self
			.dial_tasks
			.borrow()
			.get(&attempt)
			.and_then(|task| task.session.clone());
		if let Some(session) = session
			&& !session.released.get()
		{
			// The connector that made this session heard why it ended, and the
			// dial reports that. Its retirement records a channel that failed to close.
			let _ = close_dial_session(session).await;
		}
	}

	async fn join_dial_retirement(&self, attempt: (u64, usize)) {
		let (session, unadmitted) = {
			let mut tasks = self.dial_tasks.borrow_mut();
			let Some(task) = tasks.get_mut(&attempt) else {
				return;
			};
			(task.session.take(), std::mem::take(&mut task.unadmitted))
		};
		if let Some(session) = session
			&& !session.released.get()
		{
			// The session's retirement task already records physical close failures.
			let _ = close_dial_session(session).await;
		}
		for UnadmittedDialRetirement { task, outcome } in unadmitted {
			match task.await {
				Ok(()) => {
					if let Some(Err(error)) = outcome.borrow_mut().take() {
						self.record_retirement_failure(error);
					}
				}
				Err(error) => self.record_retirement_failure(Error::with_detail(
					sys::ERR_INTERNAL,
					format!("unadmitted dial retirement ended: {error}"),
				)),
			}
		}
	}

	/// Spawn one detached DIAL executor under this Host's terminal lifetime.
	/// Tokio cancellation is the right primitive here: every binding task runs
	/// on one current-thread LocalSet, so close cannot race a task on
	/// another thread, and `abort` prevents its next poll before FFI teardown.
	pub(crate) fn spawn_dial_task<F, Fut>(self: &Rc<Self>, ticket: u64, route_index: usize, run: F) -> Result<bool>
	where
		F: FnOnce(Rc<HostShared>) -> Fut + 'static,
		Fut: Future<Output = ()> + 'static,
	{
		if self.raw.get().is_null() {
			return Ok(false);
		}
		let host = Rc::clone(self);
		let registration = DialTaskRegistration {
			host: Rc::downgrade(self),
			attempt: (ticket, route_index),
			_owned: self.start_owned_task()?,
		};
		let observer = Rc::clone(&host);
		let Some(worker) = try_spawn_local_handle(async move { run(host).await }) else {
			return Ok(false);
		};
		let abort = worker.abort_handle();
		let worker = std::mem::DropGuard::new(worker, |task| task.abort());
		// The successful worker spawn established that this is a LocalSet.
		let observer_task = tokio::task::spawn_local(async move {
			let _registration = registration;
			let mut worker = worker;
			let outcome = (&mut *worker).await;
			drop(std::mem::DropGuard::dismiss(worker));
			observer.join_dial_retirement((ticket, route_index)).await;
			if let Err(join) = outcome {
				if join.is_cancelled() {
					return;
				}
				let primary = if join.is_panic() {
					Error::with_detail(
						sys::ERR_INTERNAL,
						format!(
							"dial task panicked: {}",
							crate::panic_message(join.into_panic().as_ref())
						),
					)
				} else {
					Error::with_detail(sys::ERR_INTERNAL, format!("dial task failed: {join}"))
				};
				let reported = crate::dial::report_dial_failure(
					&observer,
					ticket,
					route_index,
					crate::RouteFailure::PeerUnreachable,
					primary.message().unwrap_or("connector task ended"),
				)
				.await;
				observer.report_host_failure("host.action", &crate::retain_cleanup_failure(primary, reported));
				observer.drive().await;
			}
		});
		self.dial_tasks.borrow_mut().insert(
			(ticket, route_index),
			DialTask {
				worker: abort,
				observer: Some(observer_task),
				session: None,
				unadmitted: Vec::new(),
			},
		);
		Ok(true)
	}

	pub(crate) async fn cancel_dial_task(&self, ticket: u64, route_index: usize) -> Result<()> {
		let observer = {
			let mut tasks = self.dial_tasks.borrow_mut();
			if let Some(task) = tasks.get_mut(&(ticket, route_index)) {
				let Some(observer) = task.observer.take() else {
					// The first cancellation still owns the acknowledgement.
					return Ok(());
				};
				task.worker.abort();
				Some(observer)
			} else {
				None
			}
		};
		let task_failure = if let Some(observer) = observer {
			match observer.await {
				Ok(()) => None,
				Err(join) if join.is_cancelled() => None,
				Err(join) if join.is_panic() => Some(Error::with_detail(
					sys::ERR_INTERNAL,
					format!(
						"dial task panicked: {}",
						crate::panic_message(join.into_panic().as_ref())
					),
				)),
				Err(join) => Some(Error::with_detail(
					sys::ERR_INTERNAL,
					format!("dial task join failed: {join}"),
				)),
			}
		} else {
			None
		};
		// SAFETY: `self.raw()` is this `HostShared`'s handle from `glowcap_host_new_in`, which the callee refuses as a
		// null host once teardown has cleared it; `ticket` and `route_index` are plain integers and no pointer is
		// passed.
		let cancellation = check_host(unsafe { ffi::glowcap_host_dial_cancelled(self.raw(), ticket, route_index) });
		match task_failure {
			Some(primary) => Err(crate::retain_cleanup_failure(primary, cancellation)),
			None => cancellation,
		}
	}
}

#[cfg(test)]
mod tests {
	use super::*;
	use std::task::{Context, Poll};

	struct NotifyOnClose(Rc<tokio::sync::Notify>);
	impl crate::ChannelClose for NotifyOnClose {
		fn poll_close(&mut self, _: &mut Context<'_>) -> Poll<std::io::Result<()>> {
			self.0.notify_one();
			Poll::Ready(Ok(()))
		}
	}

	/// The retirement join takes the close outcome between the close task
	/// finishing and the origin's call resuming. The task queue is FIFO, and
	/// the join is woken by the close itself, ahead of the origin's wake.
	#[tokio::test]
	async fn an_origin_whose_retirement_the_join_already_took_is_not_refused() {
		tokio::task::LocalSet::new()
			.run_until(async {
				tokio::time::timeout(std::time::Duration::from_secs(4), async {
					let shared = crate::Host::new_host().shared();
					let attempt = (1, 0);
					let closing = Rc::new(tokio::sync::Notify::new());
					let (stream, _peer) = tokio::io::duplex(64);
					let (reader, writer) = tokio::io::split(stream);
					let channel = crate::Channel::byte_stream(reader, writer, NotifyOnClose(Rc::clone(&closing)));
					let (settled, result) = oneshot::channel();
					let spawned = shared
						.spawn_dial_task(attempt.0, attempt.1, move |host| async move {
							let _ = settled.send(host.close_unadmitted_dial_channel(attempt, channel).await);
						})
						.unwrap();
					assert!(spawned);
					let join = tokio::task::spawn_local({
						let shared = Rc::clone(&shared);
						async move {
							closing.notified().await;
							let tasks = shared.dial_tasks.borrow();
							let row = tasks.get(&attempt).expect("the dial row");
							let taken = row.unadmitted[0].outcome.borrow_mut().take();
							taken.expect("the close outcome was set before the join ran")
						}
					});
					assert!(join.await.unwrap().is_ok());
					assert!(result.await.expect("the origin settled").is_ok());
				})
				.await
				.expect("the origin must settle");
			})
			.await;
	}
}
