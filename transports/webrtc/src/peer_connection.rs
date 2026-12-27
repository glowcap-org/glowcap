//! Construction of one data-channel-only WebRTC peer on the endpoint runtime.

use std::sync::Arc;
use std::time::Duration;

use webrtc::peer_connection::{
	MediaEngine, PeerConnection, PeerConnectionBuilder, PeerConnectionEventHandler, RTCConfigurationBuilder,
	RTCIceServer, Registry, SettingEngineBuilder, register_default_interceptors,
};
use webrtc::runtime::TokioRuntime;

use glowcap_sidecar_runtime::RuntimeOwner;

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

/// Build one peer within the signaling step bound. The WebRTC library starts
/// the connection's driver task before its build returns, and dropping the
/// build would leave that task and its sockets running with no handle to close
/// them. So the build runs as its own task, and one that outlives the bound is
/// closed when it finishes.
pub(crate) fn build(
	runtime: &RuntimeOwner,
	handler: Arc<dyn PeerConnectionEventHandler>,
	ice_servers: &[RTCIceServer],
	include_loopback: bool,
	receive_buffer_bound: usize,
	send_buffer_bound: usize,
) -> Option<Arc<dyn PeerConnection>> {
	let mut building = spawn_build(
		runtime,
		handler,
		ice_servers,
		include_loopback,
		receive_buffer_bound,
		send_buffer_bound,
	)?;
	match runtime.block_on_within(SIGNALING_STEP_TIMEOUT, &mut building) {
		// A build task that panicked built nothing.
		Some(built) => built.ok()?,
		None => {
			close_when_built(runtime, building);
			None
		}
	}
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

/// Close the connection of a build no caller is waiting for any more.
pub(crate) fn close_when_built(runtime: &RuntimeOwner, building: Building) {
	runtime.spawn(async move {
		if let Ok(Some(late)) = building.await {
			// best-effort: no caller ever held this connection, so a failed
			// close has nobody to report to and nothing to retry.
			let _ = late.close().await;
		}
	});
}

pub(crate) fn udp_bind_addrs(include_loopback: bool) -> Vec<String> {
	let mut addrs = vec!["0.0.0.0:0".to_owned()];
	if include_loopback {
		addrs.push("127.0.0.1:0".to_owned());
	}
	addrs
}
