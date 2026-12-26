//! A session the Host dialed for itself has no caller. The Host keeps the
//! failure it ends with.
use std::cell::RefCell;

use tokio::io::AsyncWriteExt;

use super::support::*;
use crate::PendingWork;

#[tokio::test(start_paused = true)]
async fn the_failure_of_an_adopted_dial_is_on_the_hosts_list_once() {
	LocalSet::new()
		.run_until(async {
			let address = "127.0.0.1:9018";
			let locator = crate::Locator::bare(crate::TRANSPORT_TCP, address);
			let exporter = Host::new_host();
			exporter.set_advertised_locator(&locator).unwrap();
			exporter.publish("svc", || Box::new(|_, _| Ok(Argument::Void))).unwrap();
			let (client, mut near) = tokio::io::duplex(1 << 16);
			let (mut far, server) = tokio::io::duplex(1 << 16);
			let accepting = tokio::task::spawn_local({
				let exporter = exporter.clone();
				async move {
					let budget = Some(Duration::from_secs(2));
					Session::accept_over(&exporter, "tcp", address, address, server, budget)
						.await
						.unwrap()
				}
			});
			let client = RefCell::new(Some(client));
			let connector = crate::Connector::new(&[crate::TRANSPORT_TCP], move |host, locator, origin, _, budget| {
				let channel = crate::Channel::stream(client.borrow_mut().take().unwrap());
				Box::pin(async move { origin.dial_channel(&host, locator, channel, budget, None).await })
			})
			.unwrap();
			let host = Host::new_host();
			host.install_connectors(&[connector]).unwrap();
			let fetched = tokio::select! {
				fetched = host.fetch_at(&locator, "svc") => fetched.unwrap(),
				_ = tokio::io::copy_bidirectional(&mut near, &mut far) => panic!("the carrier ended first"),
			};
			assert!(host.take_failures().unwrap().is_empty());

			near.write_all(b"x").await.unwrap();
			tokio::time::sleep(Duration::from_secs(1)).await;
			assert!(host.shared().sessions.borrow().is_empty(), "the failed session is open");
			let failures = host.take_failures().unwrap();
			assert_eq!(failures.len(), 1, "{failures:?}");
			assert_eq!(failures[0].operation, "host.action");
			assert!(failures[0].primary_message.contains("MalformedFrame"), "{failures:?}");

			drop(fetched);
			host.close(PendingWork::Cancel).await.unwrap();
			drop(accepting.await.unwrap());
			// The exporter's partner vanished, which its Host may retain.
			exporter.close(PendingWork::Cancel).await.unwrap();
		})
		.await;
}
