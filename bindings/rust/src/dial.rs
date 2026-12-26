//! Transport-neutral connection and handoff dialing.
//!
//! FFI I/O enters through an explicitly selected [`Provider`]. An embedder
//! that owns channel establishment supplies a [`Connector`]. Transport modules
//! construct both values and own locator interpretation. This module owns only
//! Host lifetime, loop adoption, handshake budgets, and terminal reporting of
//! byte-fed DIAL actions.

use std::rc::Rc;
use std::time::Duration;

use crate::host::{Host, HostShared};
use crate::session::{HANDSHAKE_TIMEOUT, Session};
use crate::uri::{Locator, OwnedLocator};
use crate::{Connector, DialOrigin, Error, Result, TransportOperationOptions, sys};

pub(crate) async fn dial_with_connector(
	connector: Connector,
	locator: &Locator,
	host: Host,
	origin: DialOrigin,
	transport_options: Option<&[u8]>,
	handshake_timeout: Option<Duration>,
) -> Result<Session> {
	if !connector.supports(&locator.transport) {
		return Err(Error::with_detail(
			sys::ERR_INVALID_ARGUMENT,
			format!("connector does not advertise transport {:?}", locator.transport),
		));
	}
	#[cfg(not(target_arch = "wasm32"))]
	if host.shared().driver_loop().is_some() {
		return Err(Error::with_detail(
			sys::ERR_INVALID_ARGUMENT,
			"a driver-loop Host cannot open an embedder-owned byte channel".to_string(),
		));
	}
	let session = connector
		.connect(host, locator, origin, transport_options, handshake_timeout)
		.await?;
	Ok(session)
}

pub(crate) async fn dial_exporter(locator: &Locator, host: Rc<HostShared>, origin: DialOrigin) -> Result<Session> {
	let host = Host::from_shared(host);
	let connector = host.shared().connector(&locator.transport).ok_or_else(|| {
		Error::transport_unavailable(format!(
			"byte-fed Host has no connector for transport {:?}",
			locator.transport
		))
	})?;
	dial_with_connector(connector, locator, host, origin, None, Some(HANDSHAKE_TIMEOUT)).await
}

/// Execute one byte-fed Host DIAL action and report its terminal result.
pub(crate) async fn run_dial_ticket(host: &Rc<HostShared>, ticket: u64, route_index: usize) -> Result<()> {
	use crate::host::{check_host, try_spawn_local};
	use crate::sys::host as ffi;

	let mut opened: Option<Session> = None;
	let result: Result<()> = async {
		// SAFETY: `GlowcapLocatorView` is a plain C struct of integers and null pointers; all-zero is a valid value,
		// and `glowcap_host_pending_dial` fills it before it is read.
		let mut view = unsafe { core::mem::zeroed::<sys::GlowcapLocatorView>() };
		let mut hint_count = 0usize;
		let mut hints: Vec<sys::GlowcapLocatorHintView>;
		// SAFETY: `host.raw()` is the `HostShared` handle held by this `Rc`, which the callee refuses as a null host
		// once teardown has cleared it; `ticket` and `route_index` are plain integers, and the null hint storage with
		// capacity zero is the size probe; `view` and `hint_count` are local out-parameters.
		let probe_rc = unsafe {
			ffi::glowcap_host_pending_dial(
				host.raw(),
				ticket,
				route_index,
				core::ptr::null_mut(),
				0,
				&mut view,
				&mut hint_count,
			)
		};
		if probe_rc == sys::ERR_BUFFER_TOO_SMALL {
			// SAFETY: `GlowcapLocatorHintView` is a plain C struct of integers and null pointers; all-zero is a valid
			// value, and the second `glowcap_host_pending_dial` call fills each element before it is read.
			hints = vec![unsafe { core::mem::zeroed::<sys::GlowcapLocatorHintView>() }; hint_count];
			// SAFETY: as the `glowcap_host_pending_dial` probe call above for `host.raw()`, `ticket`, `route_index`,
			// `view` and `hint_count`; `hints` is a live local `Vec` of `hints.len()` elements, the exact capacity the
			// probe reported, which the callee fills during the call and which stays alive as the storage behind
			// `view`.
			check_host(unsafe {
				ffi::glowcap_host_pending_dial(
					host.raw(),
					ticket,
					route_index,
					hints.as_mut_ptr(),
					hints.len(),
					&mut view,
					&mut hint_count,
				)
			})?;
		} else {
			check_host(probe_rc)?;
		}
		let locator = OwnedLocator::clone_view(&view)?.value()?;
		// Resolve the borrowed core session before yielding. This is a view of
		// the existing wrapper, never an extra owner of its transport lifetime.
		let mut source = core::ptr::null_mut();
		// SAFETY: as the `glowcap_host_pending_dial` probe call above for `host.raw()`, `ticket` and `route_index`;
		// `source` is a local out-parameter the callee fills with a session handle borrowed from a live session, which
		// is only looked up and never released here.
		check_host(unsafe { ffi::glowcap_host_pending_dial_introducer(host.raw(), ticket, route_index, &mut source) })?;
		let introducer = if source.is_null() {
			None
		} else {
			Some(Session::view(host.session_for_ptr(source).ok_or_else(|| {
				Error::with_detail(
					sys::ERR_INTERNAL,
					"pending dial introducer has no byte-fed session wrapper".into(),
				)
			})?))
		};
		let origin = DialOrigin::Pending {
			introducer,
			ticket,
			route_index,
		};
		let session = Box::pin(dial_exporter(&locator, Rc::clone(host), origin)).await?;
		host.guard_handle()?;
		opened = Some(session);
		// Admit the owner task before reporting the connection to the core. Once
		// `glowcap_host_dialed` commits, failure is not retryable as a dial, and
		// this gate keeps task admission on the refusal side of that boundary.
		let (serve_tx, serve_rx) = tokio::sync::oneshot::channel::<Session>();
		let owner = Rc::clone(host);
		if !try_spawn_local(async move {
			if let Ok(session) = serve_rx.await {
				if let Err(error) = session.serve().await {
					owner.report_host_failure("host.action", &error);
					session.close_transport();
				}
				drop(session);
			}
		}) {
			return Err(Error::with_detail(
				sys::ERR_INTERNAL,
				"dial completion requires a running LocalSet".to_string(),
			));
		}
		let mut adopted = 0u8;
		let session = opened.as_ref().expect("dial report owns its session");
		let committed = submit_dial_report(host, || {
			let raw_session = session.raw_session();
			if raw_session.is_null() {
				return Err(Error::with_detail(
					sys::ERR_CLOSED,
					"the session has been released".to_string(),
				));
			}
			// SAFETY: the session is live on this owner thread and the callee
			// writes to the adopted out-parameter only during the call.
			Ok(unsafe { ffi::glowcap_host_dialed(host.raw(), ticket, route_index, raw_session, &mut adopted) })
		})
		.await?;
		if !committed || adopted == 0 {
			let session = opened.take().expect("unadopted dial remains owned");
			session.close(crate::PendingWork::Cancel).await?;
			host.forget_dial_session((ticket, route_index));
			return Ok(());
		}
		// The adopted Session is now a Host resource. Never close it on the
		// attempt's retirement path.
		host.forget_dial_session((ticket, route_index));
		let session = opened
			.take()
			.expect("reported session remains owned")
			.into_host_retained();
		serve_tx.send(session).map_err(|_| {
			Error::with_detail(
				sys::ERR_INTERNAL,
				"the admitted dial owner task ended before handoff".to_string(),
			)
		})?;
		Ok(())
	}
	.await;
	match result {
		Ok(()) => Ok(()),
		Err(error) => {
			if let Some(session) = opened.take()
				&& let Err(cleanup) = session.close(crate::PendingWork::Cancel).await
			{
				host.record_background_failure(error.clone().with_secondary(cleanup));
			}
			if let Err(cleanup) = host.close_failed_dial_session((ticket, route_index)).await {
				host.record_background_failure(error.clone().with_secondary(cleanup));
			}
			// FINISH still owns admitted dials and needs their terminal report.
			// A released Host has no handle left to report to.
			if host.raw().is_null() {
				return Ok(());
			}
			let cause = crate::RouteFailure::from_cause(error.cause()).unwrap_or(crate::RouteFailure::PeerUnreachable);
			// The route cause travels separately; keep the connector diagnostic
			// bytes without rendering the enclosing exporter label twice.
			let reason = if cause == crate::RouteFailure::TransportUnavailable {
				format!(
					"glowcap error {}: {}",
					error.code(),
					error.message().unwrap_or_default()
				)
			} else {
				error.to_string()
			};
			report_dial_failure(host, ticket, route_index, cause, &reason).await
		}
	}
}

pub(crate) async fn report_dial_failure(
	host: &Rc<HostShared>,
	ticket: u64,
	route_index: usize,
	cause: crate::RouteFailure,
	reason: &str,
) -> Result<()> {
	use crate::sys::host as ffi;

	submit_dial_report(host, || {
		// SAFETY: host owns the handle on this task's owner thread. The
		// callee reads the reason only during this call.
		Ok(unsafe {
			ffi::glowcap_host_dial_failed(
				host.raw(),
				ticket,
				route_index,
				cause as u32,
				reason.as_ptr(),
				reason.len(),
			)
		})
	})
	.await
	.map(|_| ())
}

pub(crate) async fn submit_dial_report(host: &Rc<HostShared>, mut submit: impl FnMut() -> Result<i32>) -> Result<bool> {
	while !host.raw().is_null() {
		let result = submit()?;
		if result != sys::ERR_INTERNAL {
			crate::host::check_host(result)?;
			return Ok(true);
		}
		// An allocation refusal leaves the exact report uncommitted.
		host.next_tick().await;
	}
	Ok(false)
}

/// Per-operation connection policy.
///
/// Runtime composition and handshake policy are configured once on
/// [`crate::RuntimeConfig`]. This value carries only typed overrides for this
/// dial, and its borrowed wire representation remains valid for the complete
/// connect future.
#[derive(Clone, Copy, Debug, Default)]
pub struct ConnectOptions<'a> {
	transport: Option<&'a dyn TransportOperationOptions>,
}

impl<'a> ConnectOptions<'a> {
	/// Borrow one transport package's typed policy for this operation.
	pub fn with_transport(mut self, options: &'a dyn TransportOperationOptions) -> Self {
		self.transport = Some(options);
		self
	}

	pub(crate) fn transport_options(&self, locator: &Locator) -> Result<Option<&'a [u8]>> {
		if let Some(options) = self.transport {
			if !options.supports(&locator.transport) {
				return Err(Error::with_detail(
					sys::ERR_INVALID_ARGUMENT,
					format!("connection options do not apply to transport {:?}", locator.transport),
				));
			}
			return Ok(Some(options.as_bytes()));
		}
		Ok(None)
	}
}

#[cfg(test)]
mod tests {
	use std::{
		future::Future,
		pin::Pin,
		task::{Context, Poll},
	};
	use tokio::sync::oneshot;

	use super::*;

	struct HeldClose {
		started: Option<oneshot::Sender<()>>,
		release: oneshot::Receiver<()>,
	}
	impl crate::ChannelClose for HeldClose {
		fn poll_close(&mut self, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
			if let Some(started) = self.started.take() {
				started.send(()).unwrap();
			}
			Pin::new(&mut self.release)
				.poll(cx)
				.map(|released| released.map_err(|_| std::io::Error::other("the test abandoned channel retirement")))
		}
	}

	#[tokio::test]
	async fn a_detached_dial_origin_settles_after_its_worker_has_ended() {
		// A detached `DialOrigin` calls `dial_channel` after its worker ended. This
		// checks only an error and no panic, not which side reads the close first.
		tokio::task::LocalSet::new()
			.run_until(async {
				tokio::time::timeout(Duration::from_secs(4), async {
					let (started, closing) = oneshot::channel();
					let (release, held) = oneshot::channel();
					let (stream, _peer) = tokio::io::duplex(4096);
					let (reader, writer) = tokio::io::split(stream);
					let channel = crate::Channel::byte_stream(
						reader,
						writer,
						HeldClose {
							started: Some(started),
							release: held,
						},
					);
					let slots = std::cell::RefCell::new(Some((channel, closing)));
					let (settled, result) = oneshot::channel();
					let settled = std::cell::RefCell::new(Some(settled));
					let connector = Connector::new(&[crate::TRANSPORT_TCP], move |host, _, origin, _, budget| {
						let (channel, closing) = slots.borrow_mut().take().unwrap();
						let settled = settled.borrow_mut().take().unwrap();
						Box::pin(async move {
							// The exact pending mint refuses, so the channel retires
							// through the Host while the origin's task waits on it.
							host.shared().close_host(crate::PendingWork::Cancel)?;
							tokio::task::spawn_local(async move {
								let locator = Locator::bare(crate::TRANSPORT_TCP, "127.0.0.1:9012");
								let dialed = origin.dial_channel(&host, &locator, channel, budget, None).await;
								let _ = settled.send(dialed.map(|_| ()));
							});
							// The worker ends only once the detached task's close runs.
							closing.await.unwrap();
							Err(Error::with_detail(
								sys::ERR_INTERNAL,
								"the connector ended before its detached origin".to_string(),
							))
						})
					})
					.unwrap();
					let host = Host::new_host();
					host.install_connectors(&[connector]).unwrap();
					let dial = tokio::task::spawn_local({
						let host = host.clone();
						async move {
							let locator = Locator::bare(crate::TRANSPORT_TCP, "127.0.0.1:9012");
							host.fetch_at(&locator, "svc").await
						}
					});
					release.send(()).unwrap();
					// A panic in the detached task drops `settled` unsent.
					assert!(result.await.expect("the detached origin must not panic").is_err());
					assert!(dial.await.unwrap().is_err());
					host.close(crate::PendingWork::Cancel).await.unwrap();
				})
				.await
				.expect("the detached origin must settle");
			})
			.await;
	}

	#[tokio::test]
	async fn cancel_dial_acknowledges_only_after_the_attempt_channel_retires() {
		use std::{future::Future, task::Poll};
		use tokio::{io::AsyncReadExt, sync::oneshot};

		tokio::task::LocalSet::new()
			.run_until(async {
				tokio::time::timeout(Duration::from_secs(4), async {
					let held_channel = || {
						let (started, closing) = oneshot::channel();
						let (release, held) = oneshot::channel();
						let (stream, peer) = tokio::io::duplex(4096);
						let (reader, writer) = tokio::io::split(stream);
						let channel = crate::Channel::byte_stream(
							reader,
							writer,
							HeldClose {
								started: Some(started),
								release: held,
							},
						);
						(channel, peer, closing, release)
					};
					for (mint_refused, reused_origin) in [(false, false), (true, false), (false, true)] {
						let (channel, mut peer, closing, release) = held_channel();
						let (duplicate, _duplicate_peer, duplicate_closing, duplicate_release) = held_channel();
						let channels = std::cell::RefCell::new(Some((channel, duplicate)));
						let connector =
							Connector::new(&[crate::TRANSPORT_TCP], move |host, locator, origin, _, budget| {
								let (channel, duplicate) = channels.borrow_mut().take().unwrap();
								Box::pin(async move {
									if mint_refused {
										// Queue CANCEL_DIAL while the route still owns this
										// channel. The exact pending mint must now refuse.
										host.shared().close_host(crate::PendingWork::Cancel)?;
									}
									let first = origin.dial_channel(&host, locator, channel, budget, None);
									if reused_origin {
										// The first poll mints one Session and leaves its handshake
										// pending. Reusing the origin cannot mint a second Session.
										tokio::pin!(first);
										std::future::poll_fn(|cx| {
											assert!(first.as_mut().poll(cx).is_pending());
											Poll::Ready(())
										})
										.await;
										origin.dial_channel(&host, locator, duplicate, budget, None).await
									} else {
										first.await
									}
								})
							})
							.unwrap();
						let host = Host::new_host();
						let shared = host.shared();
						host.install_connectors(&[connector]).unwrap();
						let dial = tokio::task::spawn_local({
							let host = host.clone();
							async move {
								let locator = Locator::bare(crate::TRANSPORT_TCP, "127.0.0.1:9012");
								host.fetch_at(&locator, "svc").await
							}
						});
						if !mint_refused {
							if reused_origin {
								duplicate_closing.await.unwrap();
							} else {
								// One start-session byte proves the Session was minted
								// and is awaiting its silent peer.
								peer.read_exact(&mut [0]).await.unwrap();
							}
							shared.close_host(crate::PendingWork::Cancel).unwrap();
						}
						closing.await.unwrap();
						assert_eq!(shared.sessions.borrow().is_empty(), mint_refused);
						let release = if reused_origin {
							// Retire the admitted Session. The refused channel must
							// still hold up the same cancellation acknowledgement.
							release.send(()).unwrap();
							duplicate_release
						} else {
							release
						};
						let core_closed = tokio::time::timeout(Duration::from_millis(30), async {
							loop {
								let mut state = 0;
								// SAFETY: the gated retirement still owns the Rust Host
								// lifetime. The C lifecycle can settle before that wrapper
								// would release its FFI handle. State is a local output.
								crate::host::check_host(unsafe {
									crate::sys::host::glowcap_host_close_progress(
										shared.raw(),
										crate::execution::monotonic_ms(),
										&mut state,
									)
								})
								.unwrap();
								if crate::lifecycle_is_closed(state).unwrap() {
									return;
								}
								tokio::task::yield_now().await;
							}
						})
						.await;
						assert!(core_closed.is_err(), "CANCEL_DIAL acknowledged an open carrier");
						release.send(()).unwrap();
						assert!(dial.await.unwrap().is_err());
						host.close(crate::PendingWork::Cancel).await.unwrap();
					}
				})
				.await
				.expect("the dial retirement paths must settle");
			})
			.await;
	}

	#[tokio::test]
	async fn finish_allows_an_admitted_dial_to_fetch_from_a_healthy_peer() {
		tokio::task::LocalSet::new()
			.run_until(async {
				tokio::time::timeout(Duration::from_secs(6), async {
					let address = "127.0.0.1:9012";
					let locator = Locator::bare(crate::TRANSPORT_TCP, address);
					let exporter = Host::new_host();
					exporter.set_advertised_locator(&locator).unwrap();
					exporter
						.publish("svc", || Box::new(|_, _| Ok(crate::Argument::Void)))
						.unwrap();
					let (client, server) = tokio::io::duplex(4096);
					let peer = tokio::task::spawn_local(async move {
						let ready = Session::accept_over(
							&exporter,
							"tcp",
							address,
							address,
							server,
							Some(Duration::from_secs(2)),
						)
						.await
						.unwrap();
						ready.serve().await.unwrap();
					});
					let started = Rc::new(tokio::sync::Notify::new());
					let release = Rc::new(tokio::sync::Notify::new());
					let connector = Connector::new(&[crate::TRANSPORT_TCP], {
						let client = std::cell::RefCell::new(Some(client));
						let started = Rc::clone(&started);
						let release = Rc::clone(&release);
						move |host, locator, origin, _, budget| {
							let client = client.borrow_mut().take().unwrap();
							let started = Rc::clone(&started);
							let release = Rc::clone(&release);
							Box::pin(async move {
								started.notify_one();
								release.notified().await;
								origin
									.dial_channel(&host, locator, crate::Channel::stream(client), budget, None)
									.await
							})
						}
					})
					.unwrap();
					let host = Host::new_host();
					host.install_connectors(&[connector]).unwrap();
					let fetch = tokio::task::spawn_local({
						let host = host.clone();
						async move { host.fetch_at(&locator, "svc").await }
					});
					started.notified().await;
					let finish = crate::PendingWork::Finish { grace: None };
					host.shared().close_host(finish).unwrap();
					release.notify_one();
					let fetched = tokio::time::timeout(Duration::from_secs(3), fetch)
						.await
						.expect("admitted fetch must settle")
						.unwrap();
					drop(fetched.expect("admitted fetch must succeed"));
					tokio::time::timeout(Duration::from_secs(1), host.close(finish))
						.await
						.expect("FINISH must complete after the fetch")
						.unwrap();
					tokio::time::timeout(Duration::from_secs(1), peer)
						.await
						.expect("the exporter must observe transport shutdown")
						.unwrap();
				})
				.await
				.expect("admitted dial and FINISH must both settle");
			})
			.await;
	}

	#[tokio::test]
	async fn a_connector_can_drive_its_own_cancel_action() {
		tokio::task::LocalSet::new()
			.run_until(async {
				tokio::time::timeout(Duration::from_secs(3), async {
					let (dropped, retired) = tokio::sync::oneshot::channel();
					let dropped = Rc::new(std::cell::RefCell::new(Some(dropped)));
					struct ReportDrop(Option<tokio::sync::oneshot::Sender<()>>);
					impl Drop for ReportDrop {
						fn drop(&mut self) {
							if let Some(dropped) = self.0.take() {
								let _ = dropped.send(());
							}
						}
					}
					let connector = Connector::new(&[crate::TRANSPORT_TCP], move |host, _, _, _, _| {
						let probe = ReportDrop(dropped.borrow_mut().take());
						Box::pin(async move {
							let _probe = probe;
							let shared = host.shared();
							shared.close_host(crate::PendingWork::Cancel)?;
							shared.kick_actions().await?;
							std::future::pending().await
						})
					})
					.unwrap();
					let host = Host::new_host();
					host.install_connectors(&[connector]).unwrap();
					assert!(host.enliven("ocapn://127.0.0.1%3A7331.tcp/s/d2lkZ2V0").await.is_err());
					retired.await.unwrap();
					host.close(crate::PendingWork::Cancel).await.unwrap();
				})
				.await
				.expect("CANCEL must join the connector that drove the cancel action");
			})
			.await;
	}

	#[tokio::test]
	async fn a_connector_failure_during_finish_settles_the_pending_dial() {
		tokio::task::LocalSet::new()
			.run_until(async {
				tokio::time::timeout(Duration::from_secs(3), async {
					let started = Rc::new(tokio::sync::Notify::new());
					let fail = Rc::new(tokio::sync::Notify::new());
					let connector = Connector::new(&[crate::TRANSPORT_TCP], {
						let started = Rc::clone(&started);
						let fail = Rc::clone(&fail);
						move |_host, _locator, _origin, _options, _timeout| {
							let started = Rc::clone(&started);
							let fail = Rc::clone(&fail);
							Box::pin(async move {
								started.notify_one();
								fail.notified().await;
								Err(Error::with_detail(sys::ERR_IO, "scripted connector failure".into()))
							})
						}
					})
					.unwrap();
					let host = Host::new_host();
					host.install_connectors(&[connector]).unwrap();
					let dial = tokio::task::spawn_local({
						let host = host.clone();
						async move { host.enliven("ocapn://127.0.0.1%3A7331.tcp/s/d2lkZ2V0").await }
					});
					started.notified().await;
					let finish = crate::PendingWork::Finish { grace: None };
					host.shared().close_host(finish).unwrap();
					fail.notify_one();
					let failure = dial.await.unwrap().unwrap_err();
					assert!(failure.to_string().contains("scripted connector failure"), "{failure}");
					host.close(finish).await.unwrap();
				})
				.await
				.expect("FINISH must observe the connector's terminal result");
			})
			.await;
	}
}
