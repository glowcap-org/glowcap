//! One deadline ends a close its partner or its channel never finishes.
//! Paused time runs that deadline as soon as every task waits.

use super::flush::FlushStream;
use super::support::*;
use crate::session_shared::SessionShared;

/// A channel close that never completes, which records its own drop.
struct StuckClose(Rc<Cell<bool>>);
impl crate::ChannelClose for StuckClose {
	fn poll_close(&mut self, _cx: &mut std::task::Context<'_>) -> std::task::Poll<std::io::Result<()>> {
		std::task::Poll::Pending
	}
}
impl Drop for StuckClose {
	fn drop(&mut self) {
		self.0.set(true);
	}
}

/// A Host and one dialed Session of it over `channel`, with no partner.
pub(super) fn dialed_over(channel: crate::Channel) -> (Host, Session) {
	let host = Host::new_host();
	let shared_host = host.shared();
	let locator = crate::Locator::bare(crate::abi_constants::TRANSPORT_TCP, "127.0.0.1:1");
	let owned = crate::uri::OwnedLocator::new(&locator).unwrap();
	let mut ptr = core::ptr::null_mut();
	// SAFETY: `shared_host.raw()` is the live handle of the `Host` made above. `owned` outlives the call, which copies
	// its view, and `ptr` is a local out-parameter the callee fills with a host-owned session handle.
	crate::host::check_host(unsafe {
		ffi::glowcap_host_session_open_dialed_locator(shared_host.raw(), owned.borrow_view().unwrap(), &mut ptr)
	})
	.unwrap();
	let shared = SessionShared::new_channel(ptr, shared_host, channel);
	(host, Session::owning(shared))
}

/// A stream that takes every write and never finishes a flush, as a partner
/// that stopped reading does.
fn unread_channel() -> crate::Channel {
	crate::Channel::stream(FlushStream::pending(Rc::new(Cell::new(false))))
}

/// Await `closing`, which must refuse with a timeout naming `cause` within one
/// close deadline.
async fn missed_deadline(closing: impl std::future::Future<Output = crate::Result<()>>, cause: &str) {
	let deadline = Duration::from_millis(sys::HOST_TRANSPORT_CLOSE_MS as u64);
	let started = tokio::time::Instant::now();
	let missed = tokio::time::timeout(deadline * 4, closing)
		.await
		.expect("the close outlived its deadline")
		.unwrap_err();
	assert_eq!(missed.code(), sys::ERR_TIMEOUT);
	assert!(missed.to_string().contains(cause), "{missed}");
	let waited = started.elapsed();
	assert!(waited < deadline * 3 / 2, "the close took {waited:?}");
}

const UNREAD: &str = "the partner did not read the session's close";

#[tokio::test(start_paused = true)]
async fn a_session_close_ends_when_the_partner_never_reads() {
	LocalSet::new()
		.run_until(async {
			let (host, session) = dialed_over(unread_channel());
			missed_deadline(session.close(crate::PendingWork::Cancel), UNREAD).await;
			host.close(crate::PendingWork::Cancel).await.unwrap();
		})
		.await;
}

#[tokio::test(start_paused = true)]
async fn a_host_close_reports_a_partner_that_never_reads() {
	LocalSet::new()
		.run_until(async {
			let (host, _session) = dialed_over(unread_channel());
			missed_deadline(host.close(crate::PendingWork::Cancel), UNREAD).await;
		})
		.await;
}

#[tokio::test(start_paused = true)]
async fn a_channel_that_never_finishes_closing_ends_at_the_same_deadline() {
	LocalSet::new()
		.run_until(async {
			for unread in [false, true] {
				let dropped = Rc::new(Cell::new(false));
				let (stream, _partner) = tokio::io::duplex(1 << 16);
				let mut channel = if unread {
					unread_channel()
				} else {
					crate::Channel::stream(stream)
				};
				channel.close = Some(Box::new(StuckClose(Rc::clone(&dropped))));
				let (host, _session) = dialed_over(channel);
				// An unread partner used up the deadline, so it is the cause.
				let cause = if unread {
					UNREAD
				} else {
					"the channel did not finish closing"
				};
				missed_deadline(host.close(crate::PendingWork::Cancel), cause).await;
				assert!(dropped.get(), "the deadline kept the channel's close owner");
			}
		})
		.await;
}
