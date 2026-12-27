//! Construction of one data-channel-only WebRTC peer on the endpoint runtime.

use std::sync::Arc;
use std::time::Duration;

use webrtc::peer_connection::{
	MediaEngine, PeerConnection, PeerConnectionBuilder, PeerConnectionEventHandler, RTCConfigurationBuilder,
	RTCIceServer, Registry, SettingEngineBuilder, register_default_interceptors,
};
use webrtc::runtime::TokioRuntime;

use glowcap_sidecar_runtime::RuntimeOwner;

use super::{EndpointInner, PEER_CLOSE_TIMEOUT};

/// How long one signaling step may hold its caller: building a peer, minting or
/// applying a description, adding a candidate. Each is local work in the WebRTC
/// stack and waits on no peer, so a step still running after this is stuck. The
/// sidecar retires the peer before the caller can retry a partial step.
pub(crate) const SIGNALING_STEP_TIMEOUT: Duration = Duration::from_secs(15);

/// Only expiry drops an unfinished operation. Keep it distinct from the
/// library rejecting a description or candidate.
pub(crate) fn step<T: Send, E: Send>(
	runtime: &RuntimeOwner,
	future: impl Future<Output = Result<T, E>> + Send,
) -> Option<Result<T, E>> {
	runtime.block_on_within(SIGNALING_STEP_TIMEOUT, future)
}

type Building = tokio::task::JoinHandle<Option<Arc<dyn PeerConnection>>>;

#[derive(Debug)]
#[repr(i32)]
pub(super) enum BuildError {
	Full = super::WOULD_BLOCK,
	TimedOut = super::SIGNAL_TIMEOUT,
	Failed = super::ERR,
}

/// Build one peer within the signaling step bound. The WebRTC library starts
/// the connection's driver task before its build returns, and dropping the
/// build would leave that task and its sockets running with no handle to close
/// them. So the build runs as its own task, and one that outlives the bound is
/// closed when it finishes.
pub(super) fn build(
	endpoint: &EndpointInner,
	handler: Arc<dyn PeerConnectionEventHandler>,
) -> Result<Arc<dyn PeerConnection>, BuildError> {
	// Charge before spawning. A build that times out still owns its slot
	// while the background task owns the connection.
	let slot = endpoint
		.build_slots
		.clone()
		.try_acquire_owned()
		.map_err(|_| BuildError::Full)?;
	let building = spawn_build(
		endpoint.runtime(),
		handler,
		&endpoint.ice_servers,
		endpoint.include_loopback,
		super::SCTP_RECEIVE_BUFFER_BOUND,
		super::OUTBOUND_BUFFER_BOUND,
	)
	.ok_or(BuildError::Failed)?;
	join_build(endpoint, slot, building, SIGNALING_STEP_TIMEOUT)
}

pub(super) fn join_build(
	endpoint: &EndpointInner,
	slot: tokio::sync::OwnedSemaphorePermit,
	mut building: Building,
	bound: Duration,
) -> Result<Arc<dyn PeerConnection>, BuildError> {
	let runtime = endpoint.runtime();
	if let Some(built) = runtime.block_on_within(bound, &mut building) {
		return built.ok().flatten().ok_or(BuildError::Failed);
	}

	// Acquire before returning the refusal. The caller may free the endpoint
	// immediately, and its release must observe a failed or overdue close.
	let permit = endpoint.close_tasks.acquire();
	runtime.spawn(async move {
		let cleanup = async move {
			let closed = match building.await {
				Ok(Some(late)) => late.close().await.is_ok(),
				Ok(None) => true,
				Err(_) => false,
			};
			if closed {
				drop(slot);
			} else {
				slot.forget();
			}
			closed
		};
		tokio::pin!(cleanup);
		match tokio::time::timeout(PEER_CLOSE_TIMEOUT, &mut cleanup).await {
			Ok(true) => permit.succeed(),
			Ok(false) => drop(permit),
			Err(_) => {
				// Release has a deadline. Keep the build slot until cleanup
				// succeeds without keeping the endpoint alive.
				drop(permit);
				cleanup.await;
			}
		}
	});
	Err(BuildError::TimedOut)
}

pub(crate) fn spawn_build(
	runtime: &RuntimeOwner,
	handler: Arc<dyn PeerConnectionEventHandler>,
	ice_servers: &[RTCIceServer],
	include_loopback: bool,
	receive_buffer_bound: usize,
	send_buffer_bound: usize,
) -> Option<Building> {
	let setting_engine = SettingEngineBuilder::new()
		.with_include_loopback_candidate(include_loopback)
		.with_sctp_max_receive_buffer_size(receive_buffer_bound as u32)
		.build();

	let mut media_engine = MediaEngine::default();
	media_engine.register_default_codecs().ok()?;
	let registry = register_default_interceptors(Registry::new(), &mut media_engine).ok()?;
	let config = RTCConfigurationBuilder::new()
		.with_ice_servers(ice_servers.to_vec())
		.build();
	let udp_addrs = udp_bind_addrs(include_loopback);
	Some(runtime.spawn(async move {
		let built = PeerConnectionBuilder::new()
			.with_configuration(config)
			.with_media_engine(media_engine)
			.with_interceptor_registry(registry)
			.with_setting_engine(setting_engine)
			.with_handler(handler)
			.with_runtime(Arc::new(TokioRuntime))
			.with_udp_addrs(udp_addrs)
			.with_data_channel_send_buffer_limit(send_buffer_bound)
			.build()
			.await
			.ok()?;
		Some(Arc::new(built) as Arc<dyn PeerConnection>)
	}))
}

pub(crate) fn udp_bind_addrs(include_loopback: bool) -> Vec<String> {
	let mut addrs = vec!["0.0.0.0:0".to_owned()];
	if include_loopback {
		addrs.push("127.0.0.1:0".to_owned());
	}
	addrs
}
