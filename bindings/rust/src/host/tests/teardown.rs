//! A caller's TLS owner may outlive the binding's trace registry.
use super::*;
use std::cell::RefCell;

#[test]
fn host_release_after_trace_registry_teardown() {
	std::thread::spawn(|| {
		thread_local! {
			static OWNER: RefCell<Option<Host>> = const { RefCell::new(None) };
		}
		// Register this destructor first. Host construction then registers the
		// trace registry, whose destructor runs before the caller releases Host.
		OWNER.with(|owner| assert!(owner.borrow().is_none()));
		let host = Host::new_host();
		OWNER.with(|owner| *owner.borrow_mut() = Some(host));
	})
	.join()
	.unwrap();
}

#[cfg(feature = "tcp")]
#[tokio::test]
async fn a_failed_loop_gives_its_failure_to_each_session_it_held() {
	tokio::task::LocalSet::new()
		.run_until(async {
			let host = Host::new_host();
			let server = crate::tcp::listen(
				"127.0.0.1",
				0,
				crate::tcp::ListenOptions {
					identity: ListenerIdentity::Host(host.clone()),
					..Default::default()
				},
			)
			.await
			.unwrap();
			let runtime = crate::Runtime::open(crate::RuntimeConfig::providers([crate::tcp::provider(
				crate::tcp::Config {
					profiles: crate::tcp::Profiles::TCP,
					..Default::default()
				},
			)]))
			.await
			.unwrap();
			let locator = server.locator().unwrap();
			let (client, accepted) = tokio::join!(
				runtime.connect(&locator, crate::ConnectOptions::default()),
				server.accept()
			);
			let (client, accepted) = (client.unwrap(), accepted.unwrap());
			let failure = Error::with_detail(sys::ERR_IO, "the loop's own failure".to_string());
			host.shared().driver_loop().unwrap().fail_background(failure.clone());
			let served = tokio::time::timeout(Duration::from_secs(2), accepted.serve())
				.await
				.unwrap();
			assert_eq!(served.unwrap_err().to_string(), failure.to_string());
			let closed = tokio::time::timeout(Duration::from_secs(2), accepted.closed())
				.await
				.unwrap();
			assert_eq!(closed.unwrap_err().to_string(), failure.to_string());
			// best-effort: the failed loop already ended both owners this test asserts on.
			drop(client.close(PendingWork::Cancel).await);
			drop(runtime.close(PendingWork::Cancel).await);
		})
		.await;
}
