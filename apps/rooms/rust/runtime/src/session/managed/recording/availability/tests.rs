//! A replaced archive connection's end belongs to the old observation.
use super::*;
use glowcap::{Host, PendingWork, Runtime, RuntimeConfig, tcp};
use std::{future::poll_fn, task::Poll, time::Duration};

async fn exporter(runtime: &Runtime, seed: u8) -> (Session, tokio::task::JoinHandle<()>) {
	let server = tcp::listen(
		"127.0.0.1",
		0,
		tcp::ListenOptions {
			identity: glowcap::ListenerIdentity::Host(Host::from_seed([seed; 32]).unwrap()),
			..Default::default()
		},
	)
	.await
	.unwrap();
	let locator = tcp::locator("127.0.0.1", server.port().unwrap());
	let peer = tokio::task::spawn_local(async move {
		let accepted = server.accept().await.unwrap();
		accepted.serve().await.unwrap();
	});
	(runtime.connect(&locator, Default::default()).await.unwrap(), peer)
}

#[tokio::test]
async fn replacing_the_connection_for_the_same_archive_observes_only_its_new_end() {
	rooms_testing::local_set::run(async {
		let runtime = Runtime::open(RuntimeConfig::providers([tcp::provider(tcp::Config {
			profiles: tcp::Profiles::TCP,
			..Default::default()
		})]))
		.await
		.unwrap();
		let (old, old_peer) = exporter(&runtime, 126).await;
		let (current, current_peer) = exporter(&runtime, 127).await;
		let availability = Availability::default();
		let key = FieldKey::new(1.try_into().unwrap(), 1.try_into().unwrap());
		let device = FieldKey::new(1.try_into().unwrap(), 2.try_into().unwrap());
		let mut ending = std::pin::pin!(availability.ended());
		assert!(poll_fn(|cx| Poll::Ready(ending.as_mut().poll(cx))).await.is_pending());
		availability.observe(Some(key), Some(old.borrowed()));
		assert!(poll_fn(|cx| Poll::Ready(ending.as_mut().poll(cx))).await.is_pending());

		availability.observe(Some(key), Some(current.borrowed()));
		old.close(PendingWork::Cancel).await.unwrap();
		assert!(
			poll_fn(|cx| Poll::Ready(ending.as_mut().poll(cx))).await.is_pending(),
			"the old connection cannot report on the replacement"
		);

		current.close(PendingWork::Cancel).await.unwrap();
		availability.observe(Some(key), None);
		assert_eq!(
			tokio::time::timeout(Duration::from_secs(2), &mut ending).await.unwrap(),
			key
		);

		availability.observe(Some(key), Some(current.borrowed()));
		let mut another_end = std::pin::pin!(availability.ended());
		assert!(
			poll_fn(|cx| Poll::Ready(another_end.as_mut().poll(cx)))
				.await
				.is_pending(),
			"the same connection reports once"
		);
		availability.observe(Some(device), None);
		assert!(availability.selected.borrow().is_none());
		assert!(
			poll_fn(|cx| Poll::Ready(another_end.as_mut().poll(cx)))
				.await
				.is_pending(),
			"a local archive has no transport lifetime"
		);
		old_peer.await.unwrap();
		current_peer.await.unwrap();
	})
	.await;
}
