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
	Exited,
}

/// The writer state a `SessionShared` holds.
pub(crate) struct Outbound {
	phase: Cell<Phase>,
	// Holds a permit, so a request made before the writer parks is kept.
	wanted: Notify,
	// Signaled after every pass and when the writer exits.
	progress: Notify,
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

	/// Whether a pass is running or has been requested. While neither is true,
	/// no frame the core announced waits to be written.
	fn writing(&self) -> bool {
		self.in_pass() || self.finished.get() < self.requested.get()
	}

	fn in_pass(&self) -> bool {
		self.finished.get() < self.started.get()
	}

	/// The time left before the close deadline, `DRIVER_TRANSPORT_CLOSE_MS`
	/// after the first call. The driver gives its own transports the same time.
	pub(crate) fn close_time_left(&self) -> Duration {
		let close_by = self
			.close_by
			.get()
			.unwrap_or_else(|| Deadline::after(Duration::from_millis(sys::DRIVER_TRANSPORT_CLOSE_MS as u64)));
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
	outbound.wanted.notify_one();
	let covering = outbound.started.get() + 1;
	outbound.requested.set(covering);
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
		if outbound.finished.get() >= covering {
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

/// Whether a pass is waiting for the transport to take its frames. A requested
/// pass first gets the turn it needs to start, because one with nothing to
/// write, or with room to write it, ends in that turn.
pub(crate) async fn write_waits(shared: &SessionShared) -> Result<bool> {
	let channel = shared.pump()?;
	let outbound = &channel.outbound;
	if outbound.writing() && !outbound.in_pass() {
		tokio::task::yield_now().await;
	}
	Ok(outbound.in_pass() && !channel.retiring.get())
}

/// Write everything the Host queued before the partner ended its stream. Each
/// round drains the Host's actions and waits for the pass that takes their
/// frames. A take can release input or work that queues more, so the rounds
/// end only when a drain leaves the writer nothing to do. The drain returns
/// from its last look at the action queue without suspending, so nothing can be
/// queued between that look and the caller's close of the transport.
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
			shared.host.kick_actions().await?;
			if closed() || !outbound.writing() {
				return Ok(());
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
			outbound.closing.notify_one();
		}
		Phase::Exited => shared.close_transport(),
		Phase::Idle | Phase::Closing => {}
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
		// Read before the pass: a CLOSE that lands during it also leaves a
		// permit, so the next pass drains its frames and then closes.
		let closing = outbound.phase.get() == Phase::Closing;
		outbound.started.set(outbound.started.get() + 1);
		let drained = tokio::select! {
			biased;
			drained = super::flush_outbound(&shared) => drained,
			() = &mut deadline => {
				let unread = Error::with_detail(
					sys::ERR_TIMEOUT,
					"the partner did not read the session's close before its deadline".to_string(),
				);
				// A Host close has no session close to raise this for it.
				if shared.host.closing() {
					shared.host.record_retirement_failure(unread.clone());
				}
				Err(unread)
			}
		};
		outbound.finished.set(outbound.started.get());
		outbound.progress.notify_waiters();
		match drained {
			Err(error) => {
				if channel.retiring.get() {
					// The transport closed under this pass, so a retained
					// failure already says why and the refused write adds nothing.
					shared.record_wire_failure(error);
				} else {
					shared.record_wire_consequence(error);
				}
				shared.close_transport();
				break;
			}
			Ok(()) if closing => {
				shared.close_transport();
				break;
			}
			Ok(()) => {}
		}
	}
	outbound.phase.set(Phase::Exited);
	outbound.progress.notify_waiters();
}
