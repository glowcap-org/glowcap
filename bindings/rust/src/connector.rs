//! Explicit byte-fed transport composition.
//!
//! A [`Connector`] belongs to a transport module. It interprets that
//! transport's locators, opens the byte channel, and establishes the CapTP
//! session on a caller-owned [`Host`](crate::Host). Generic dial code only
//! verifies that the connector advertises the requested symbol and invokes it.

use core::future::Future;
use core::pin::Pin;
use core::task::{Context, Poll};
use std::rc::Rc;
use std::time::Duration;

use crate::{Error, Host, Locator, Result, Session, sys};

/// Borrowed, transport-authored policy for one connection operation.
///
/// Transport modules implement this over their typed option values. The
/// generic Runtime only verifies the advertised symbol and borrows the ABI
/// payload for the duration of the connection future.
pub trait TransportOperationOptions: core::fmt::Debug {
	fn transports(&self) -> &'static [&'static str];
	fn as_bytes(&self) -> &[u8];

	fn supports(&self, transport: &str) -> bool {
		self.transports().contains(&transport)
	}
}

/// Why the Host is opening a byte channel. Pending dials include handoff
/// redemption and select-or-dial application calls. The introducer, when
/// present, is the session that supplied the oldest remaining give, captured
/// before the connector starts. Its view does not keep a closed connection
/// open and dropping it does not close the introducing connection.
///
/// Applications can resolve signaling context from this exact session. The
/// binding neither chooses an application route nor serializes introductions.
pub enum DialOrigin {
	Explicit,
	Pending {
		introducer: Option<Session>,
		ticket: u64,
		route_index: usize,
	},
}

impl DialOrigin {
	/// Admit the opened channel under the operation that requested it.
	///
	/// A connector answering a DIAL action calls this on its origin. An
	/// explicit dial opened outside a connector uses [`Session::dial_channel`].
	pub async fn dial_channel(
		&self,
		host: &Host,
		locator: &Locator,
		channel: crate::Channel,
		handshake_timeout: Option<Duration>,
		verified_channel_key: Option<&str>,
	) -> Result<Session> {
		let attempt = match self {
			Self::Explicit => None,
			Self::Pending {
				ticket, route_index, ..
			} => Some((*ticket, *route_index)),
		};
		Session::dial_channel_with_attempt(host, locator, channel, handshake_timeout, verified_channel_key, attempt)
			.await
	}
}

pub type ConnectFuture<'a> = Pin<Box<dyn Future<Output = Result<Session>> + 'a>>;
type ConnectFn = dyn for<'a> Fn(Host, &'a Locator, DialOrigin, Option<&'a [u8]>, Option<Duration>) -> ConnectFuture<'a>;

struct ContainedConnectFuture<'a> {
	inner: Option<ConnectFuture<'a>>,
	host: Rc<crate::host::HostShared>,
}

impl Drop for ContainedConnectFuture<'_> {
	fn drop(&mut self) {
		if let Some(future) = self.inner.take()
			&& let Err(payload) = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| drop(future)))
		{
			let failure = connect_panic(payload.as_ref());
			self.host.report_host_failure("host.action", &failure);
		}
	}
}

impl Future for ContainedConnectFuture<'_> {
	type Output = Result<Session>;

	fn poll(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Self::Output> {
		let polled = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
			self.inner
				.as_mut()
				.expect("connector future was polled after completion")
				.as_mut()
				.poll(cx)
		}));
		let outcome = match polled {
			Ok(Poll::Pending) => return Poll::Pending,
			Ok(Poll::Ready(outcome)) => outcome,
			Err(payload) => Err(connect_panic(payload.as_ref())),
		};
		// The connector owns the future's destructor too. Drop the finished
		// future before reporting the outcome, under the same panic boundary.
		let finished = self.inner.take();
		let cleanup = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| drop(finished)))
			.map_err(|payload| connect_panic(payload.as_ref()));
		Poll::Ready(match outcome {
			Ok(session) => cleanup.map(|()| session),
			Err(primary) => Err(crate::retain_cleanup_failure(primary, cleanup)),
		})
	}
}

fn connect_panic(payload: &(dyn std::any::Any + Send)) -> Error {
	Error::with_detail(
		sys::ERR_INTERNAL,
		format!("connector callback panicked: {}", crate::panic_message(payload)),
	)
}

/// A configured byte-channel connector supplied explicitly by an embedder.
///
/// Native applications normally use a transport module's
/// `driver_loop::Provider`. Connectors are for runtimes that
/// own channel establishment themselves, including browser-style embeddings.
#[derive(Clone)]
pub struct Connector {
	transports: &'static [&'static str],
	connect: Rc<ConnectFn>,
}

impl Connector {
	/// Construct a connector for a static transport-symbol inventory.
	/// Transport modules own this constructor call. Generic application code
	/// normally uses their `connector` factory.
	pub fn new<F>(transports: &'static [&'static str], connect: F) -> Result<Self>
	where
		F: for<'a> Fn(Host, &'a Locator, DialOrigin, Option<&'a [u8]>, Option<Duration>) -> ConnectFuture<'a> + 'static,
	{
		if transports.is_empty() {
			return Err(Error::with_detail(
				sys::ERR_INVALID_ARGUMENT,
				"a connector must advertise at least one transport".to_string(),
			));
		}
		Ok(Self {
			transports,
			connect: Rc::new(connect),
		})
	}

	pub fn transports(&self) -> &'static [&'static str] {
		self.transports
	}

	pub(crate) fn supports(&self, transport: &str) -> bool {
		self.transports.contains(&transport)
	}

	pub(crate) fn same_instance(&self, other: &Self) -> bool {
		Rc::ptr_eq(&self.connect, &other.connect)
	}

	pub(crate) async fn connect<'a>(
		&self,
		host: Host,
		locator: &'a Locator,
		origin: DialOrigin,
		transport_options: Option<&'a [u8]>,
		handshake_timeout: Option<Duration>,
	) -> Result<Session> {
		let owner = host.shared();
		let future = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
			(self.connect)(host, locator, origin, transport_options, handshake_timeout)
		}))
		.map_err(|payload| connect_panic(payload.as_ref()))?;
		ContainedConnectFuture {
			inner: Some(future),
			host: owner,
		}
		.await
	}
}

#[cfg(test)]
mod tests {
	use super::*;

	#[test]
	fn empty_transport_inventory_is_a_typed_refusal() {
		let result = Connector::new(&[], |_host, _locator, _origin, _options, _timeout| {
			Box::pin(async { Err(Error::with_detail(sys::ERR_INTERNAL, "unused".to_string())) })
		});
		let error = result.err().expect("empty inventory is refused");
		assert_eq!(error.code(), sys::ERR_INVALID_ARGUMENT);
	}

	#[cfg(feature = "async")]
	#[tokio::test(flavor = "current_thread")]
	async fn panicking_connector_future_is_a_typed_refusal() {
		let connector = Connector::new(&["test"], |_host, _locator, _origin, _options, _timeout| {
			Box::pin(async { panic!("connector exploded") })
		})
		.unwrap();
		let host = Host::with_codec(crate::Codec::Syrup).unwrap();
		let locator = crate::uri::parse_locator("ocapn://example.test?transport=test").unwrap();
		let error = connector
			.connect(host, &locator, DialOrigin::Explicit, None, None)
			.await
			.err()
			.expect("panic is contained");
		assert_eq!(error.code(), sys::ERR_INTERNAL);
		assert!(error.to_string().contains("connector exploded"));
	}

	#[cfg(feature = "async")]
	#[tokio::test(flavor = "current_thread")]
	async fn panicking_connector_destructor_keeps_the_primary_refusal() {
		struct PanicsOnDrop;
		impl Future for PanicsOnDrop {
			type Output = Result<Session>;

			fn poll(self: Pin<&mut Self>, _: &mut Context<'_>) -> Poll<Self::Output> {
				Poll::Ready(Err(Error::with_detail(sys::ERR_IO, "connector refused".to_string())))
			}
		}
		impl Drop for PanicsOnDrop {
			fn drop(&mut self) {
				panic!("connector destructor panicked");
			}
		}
		let connector = Connector::new(&["test"], |_, _, _, _, _| Box::pin(PanicsOnDrop)).unwrap();
		let host = Host::with_codec(crate::Codec::Syrup).unwrap();
		let locator = crate::uri::parse_locator("ocapn://peer.test").unwrap();
		let error = connector
			.connect(host, &locator, DialOrigin::Explicit, None, None)
			.await
			.err()
			.unwrap();
		assert_eq!(error.code(), sys::ERR_IO);
		assert_eq!(error.message(), Some("connector refused"));
		assert!(
			error.secondary_errors()[0]
				.message()
				.unwrap()
				.contains("connector destructor panicked")
		);
	}

	#[cfg(feature = "async")]
	#[tokio::test(flavor = "current_thread")]
	async fn cancelling_a_pending_connector_contains_its_panicking_destructor() {
		struct PanicsOnDrop;
		impl Future for PanicsOnDrop {
			type Output = Result<Session>;

			fn poll(self: Pin<&mut Self>, _: &mut Context<'_>) -> Poll<Self::Output> {
				Poll::Pending
			}
		}
		impl Drop for PanicsOnDrop {
			fn drop(&mut self) {
				panic!("pending connector destructor panicked");
			}
		}
		let connector = Connector::new(&["test"], |_, _, _, _, _| Box::pin(PanicsOnDrop)).unwrap();
		let host = Host::with_codec(crate::Codec::Syrup).unwrap();
		let owner = host.shared();
		let locator = crate::uri::parse_locator("ocapn://peer.test").unwrap();
		let mut pending = Box::pin(connector.connect(host, &locator, DialOrigin::Explicit, None, None));
		assert!(
			pending
				.as_mut()
				.poll(&mut Context::from_waker(core::task::Waker::noop()))
				.is_pending()
		);
		drop(pending);
		let failures = Host::from_shared(owner).take_failures().unwrap();
		assert_eq!(failures.len(), 1, "{failures:?}");
		assert_eq!(failures[0].operation, "host.action");
		assert_eq!(failures[0].primary_result, sys::ERR_INTERNAL);
		assert!(
			failures[0]
				.primary_message
				.contains("pending connector destructor panicked")
		);
	}
}
