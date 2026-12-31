//! A session's one writer task. FLUSH and CLOSE actions wake it, and nothing
//! that reads waits on a write, so a partner slow to read cannot stop this side
//! reading. Passes are counted: a caller that must know its frames left waits
//! for the first pass that began after its request, which takes every frame
//! the core had queued by then.

use std::cell::Cell;
use std::rc::Rc;
use std::time::Duration;

use tokio::sync::Notify;

use crate::execution::Deadline;
use crate::session_shared::SessionShared;
use crate::{Error, Result, sys};

#[derive(Clone, Copy, PartialEq, Eq)]
enum Phase {
	/// No FLUSH or CLOSE has started the task.
	Idle,
	Running,
	/// A CLOSE arrived: drain what the core queued before it, then close.
	Closing,
	/// The final pressure abort was flushed; only TCP retirement remains.
	Finishing,
	Exited,
}

/// The writer state a `SessionShared` holds.
pub(crate) struct Outbound {
	phase: Cell<Phase>,
	// Holds a permit, so a request made before the writer parks is kept.
	pub(super) wanted: Notify,
	// Signaled after every pass and when the writer exits.
	pub(super) progress: Notify,
	// Signaled when a CLOSE arrives while the writer runs.
	closing: Notify,
	started: Cell<u64>,
	finished: Cell<u64>,
	// The pass that takes every frame requested so far.
	requested: Cell<u64>,
	// Set when the close begins. The writes left when the partner ends its
	// stream, the writer's final pass, and the channel's own close share it.
	close_by: Cell<Option<Deadline>>,
}

impl Outbound {
	pub(crate) fn new() -> Self {
		Self {
			phase: Cell::new(Phase::Idle),
			wanted: Notify::new(),
			progress: Notify::new(),
			closing: Notify::new(),
			started: Cell::new(0),
			finished: Cell::new(0),
			requested: Cell::new(0),
			close_by: Cell::new(None),
		}
	}

	fn request(&self) -> u64 {
		// During a pass, wake a take already waiting for memory. Saving a
		// permit here would also retry a later refusal. The pass itself
		// schedules the next one from `requested` before publishing completion.
		if self.started.get() == self.finished.get() {
			self.wanted.notify_one();
		} else {
			self.wanted.notify_waiters();
		}
		let covering = self.started.get() + 1;
		self.requested.set(covering);
		covering
	}

	/// Whether a pass is running or has been requested. While neither is true,
	/// no frame the core announced waits to be written.
	fn writing(&self) -> bool {
		self.finished.get() < self.started.get().max(self.requested.get())
	}

	/// The time left before the close deadline, `HOST_TRANSPORT_CLOSE_MS`
	/// after the first call. The driver gives its own transports the same time.
	pub(crate) fn close_time_left(&self) -> Duration {
		let close_by = self
			.close_by
			.get()
			.unwrap_or_else(|| Deadline::after(Duration::from_millis(sys::HOST_TRANSPORT_CLOSE_MS as u64)));
		self.close_by.set(Some(close_by));
		close_by.remaining()
	}
}

/// Wake the writer to drain the core's outbound frames, starting it on first
/// use. Returns before any byte is written, with the number of the pass that
/// takes every frame queued so far, for [`written`].
pub(crate) fn request_flush(shared: &Rc<SessionShared>) -> Result<u64> {
	let channel = shared.pump()?;
	let outbound = &channel.outbound;
	let covering = outbound.request();
	if outbound.phase.get() == Phase::Idle {
		// Host-owned, because a CLOSE leaves the transport close to this task
		// and the Host's release must wait for it.
		let registration = shared.host.start_owned_task()?;
		let writer = Rc::clone(shared);
		let channel = Rc::clone(channel);
		let spawned = crate::host::try_spawn_local_handle(async move {
			let _registration = registration;
			write_loop(writer, &channel).await;
		});
		if spawned.is_none() {
			return Err(Error::with_detail(
				sys::ERR_INTERNAL,
				"outbound writing requires a running LocalSet".to_string(),
			));
		}
		outbound.phase.set(Phase::Running);
	}
	Ok(covering)
}

/// Wait until pass `covering` has finished. A writer that exited first closed
/// the transport, so frames it had not taken never leave.
pub(crate) async fn written(shared: &SessionShared, covering: u64) -> Result<()> {
	let outbound = &shared.pump()?.outbound;
	loop {
		let progress = outbound.progress.notified();
		tokio::pin!(progress);
		progress.as_mut().enable();
		if outbound.finished.get() >= covering || outbound.phase.get() == Phase::Finishing {
			return Ok(());
		}
		if outbound.phase.get() == Phase::Exited {
			return Err(Error::with_detail(
				sys::ERR_CLOSED,
				"the connection closed before its queued frames were written".to_string(),
			));
		}
		progress.await;
	}
}

/// Write everything the Host queued before the partner ended its stream, then
/// report that end. Each
/// round drains the Host's actions and waits for the pass that takes their
/// frames. A take can release input or work that queues more, so the rounds
/// end only when a drain leaves the writer nothing to do. The drain returns
/// from its last look at the action queue without suspending, so nothing can be
/// queued between that look and the report.
///
/// The close deadline starts with the first round and covers them all. Fails
/// with a timeout when it passes first. A session that closes first, as a
/// failed write closes it, keeps its own terminal result, so this returns `Ok`.
pub(crate) async fn write_remaining(shared: &Rc<SessionShared>) -> Result<()> {
	let channel = shared.pump()?;
	let outbound = &channel.outbound;
	let closed = || shared.released.get() || channel.retiring.get() || shared.close_delivered();
	let rounds = async {
		loop {
			super::drained(shared).await;
			if closed() {
				return Ok(());
			}
			if !outbound.writing() {
				return shared.report_transport_closed(sys::TRANSPORT_ENDED, None);
			}
			let passed = written(shared, request_flush(shared)?).await;
			if closed() {
				return Ok(());
			}
			passed?;
		}
	};
	match crate::execution::timeout(outbound.close_time_left(), rounds).await {
		Ok(done) => done,
		Err(_) if closed() => Ok(()),
		Err(_) => Err(Error::with_detail(
			sys::ERR_TIMEOUT,
			"the partner ended its stream and the session's last frames were not written before the close deadline"
				.to_string(),
		)),
	}
}

/// Close the transport once the writer has drained every frame the core
/// queued ahead of this CLOSE, so a final abort or finish still reaches the
/// partner.
pub(crate) fn close_after_flush(shared: &Rc<SessionShared>) -> Result<()> {
	request_flush(shared)?;
	let outbound = &shared.pump()?.outbound;
	match outbound.phase.get() {
		Phase::Running => {
			outbound.phase.set(Phase::Closing);
			// Arm it at CLOSE delivery even if the final flush completes
			// before the deadline future has its first poll.
			let _ = outbound.close_time_left();
			outbound.closing.notify_one();
		}
		Phase::Exited => shared.close_transport(),
		Phase::Idle | Phase::Closing | Phase::Finishing => {}
	}
	Ok(())
}

/// Ends at the close deadline once a CLOSE reaches a running writer, so a
/// partner that stops reading cannot hold the final write open.
async fn close_deadline(outbound: &Outbound) {
	if outbound.phase.get() != Phase::Closing {
		outbound.closing.notified().await;
	}
	crate::execution::sleep(outbound.close_time_left()).await;
}

/// Each wake writes everything queued, so FLUSH actions coalesce. The pass
/// schedules an action drain as it takes each frame, so this loop starts none.
async fn write_loop(shared: Rc<SessionShared>, channel: &crate::session_shared::ChannelWire) {
	let outbound = &channel.outbound;
	// One deadline for the whole close, however many passes it takes.
	let deadline = close_deadline(outbound);
	tokio::pin!(deadline);
	loop {
		let closed = shared.closed.notified();
		tokio::pin!(closed);
		closed.as_mut().enable();
		if shared.released.get() || channel.retiring.get() {
			break;
		}
		tokio::select! {
			biased;
			() = outbound.wanted.notified() => {}
			() = closed => break,
		}
		// Read before the pass: a CLOSE that lands during it also requests
		// another pass, so the next pass drains its frames and then closes.
		let closing = outbound.phase.get() == Phase::Closing;
		outbound.started.set(outbound.started.get() + 1);
		let drained = tokio::select! {
			biased;
			drained = super::flush_outbound(&shared) => drained,
			() = &mut deadline => {
				Err(shared.missed_close_deadline("the partner did not read the session's close before its deadline"))
			}
		};
		// A request during this pass never banked a permit.
		if outbound.requested.get() > outbound.started.get() {
			outbound.wanted.notify_one();
		}
		outbound.finished.set(outbound.started.get());
		outbound.progress.notify_waiters();
		match drained {
			Err(error) if !channel.retiring.get() => {
				shared.fail_write(error);
				break;
			}
			// A write refused because the transport closed under it adds
			// nothing: that close names how the transport ended.
			Err(_) => {
				shared.close_transport();
				break;
			}
			Ok(()) if closing => {
				if super::pressure_close::wanted(&shared, channel) {
					// A reader already handling refused input may await another
					// flush. The successful final pass covers it; retirement
					// must never wait on a reader waiting on this same writer.
					outbound.phase.set(Phase::Finishing);
					outbound.progress.notify_waiters();
					if let Err(error) = super::pressure_close::finish(&shared, channel).await {
						shared.fail_write(error);
					}
				}
				shared.close_transport();
				break;
			}
			Ok(()) => {}
		}
	}
	outbound.phase.set(Phase::Exited);
	outbound.progress.notify_waiters();
}

#[test]
fn a_flush_wakes_only_the_take_already_waiting() {
	use std::task::{Context, Waker};

	let outbound = Outbound::new();
	outbound.started.set(1);
	let mut cx = Context::from_waker(Waker::noop());
	// A request during a write covers the next pass, not a future refusal.
	assert_eq!(outbound.request(), 2);
	let mut take = std::pin::pin!(outbound.wanted.notified());
	assert!(take.as_mut().poll(&mut cx).is_pending());
	assert_eq!(outbound.request(), 2);
	assert!(take.as_mut().poll(&mut cx).is_ready());
	assert!(
		std::pin::pin!(outbound.wanted.notified())
			.as_mut()
			.poll(&mut cx)
			.is_pending()
	);
}
