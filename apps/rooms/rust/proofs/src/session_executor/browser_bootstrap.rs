//! Actual tab metadata and IndexedDB Store owners preserve one confirmed root
//! through reload and refuse a simultaneous owner of the same tab identity.
use super::*;
use rooms_browser::storage::session::Prepared;
mod durability;
mod missing_metadata;
pub(super) async fn run(limits: loam::Limits) {
	let platform = rooms_browser::platform::Platform::new().unwrap();
	let tab = "executor-bootstrap-proof";
	let mut seed = None;
	let mut publication = None;
	let mut anchor = None;
	for reopening in [false, true] {
		let prepared = Prepared::open(tab, reopening, platform.clone(), || Ok(()))
			.await
			.unwrap();
		let identity = prepared.seed();
		let rival = Prepared::open(tab, reopening, platform.clone(), || {
			panic!("a rival reached the startup guard before claiming custody")
		})
		.await;
		assert!(matches!(
			rival,
			Err(rooms_runtime::Error::Coded {
				code: rooms_application::failure::FailureCode::WorkspaceAlreadyOpen,
				..
			})
		));
		if let Some(seed) = seed {
			assert_eq!(identity, seed);
		} else {
			seed = Some(identity);
		}
		let host = Host::from_seed_with_options(identity, rooms_glowcap::host_options()).unwrap();
		let mut opened = prepared
			.start(
				host.clone(),
				platform.clone(),
				limits,
				128,
				rooms_application::admission::Settings::defaults(4096, 8),
				|_, _| {},
			)
			.await
			.unwrap();
		assert_eq!(
			opened.workspace().unwrap().snapshot().await.unwrap().intent.connection,
			session::workspace::Connection::Fastest
		);
		if let Some(anchor) = anchor {
			assert_eq!(opened.anchor().encode(), anchor, "reload restores the confirmed root");
		} else {
			anchor = Some(opened.anchor().encode());
		}
		let link = opened
			.publish(&glowcap::Locator::bare("webrtc", "tab-bootstrap-proof"))
			.await
			.unwrap();
		if let Some(prior) = &publication {
			assert_eq!(&link, prior);
		} else {
			publication = Some(link);
		}
		let workspace = opened.workspace().unwrap();
		let snapshot = workspace.snapshot().await.unwrap();
		if reopening {
			assert_eq!(snapshot.intent.standing.text().as_str(), Some("browser retained"));
		} else {
			workspace
				.prepare_command(
					"browser-preserve",
					snapshot.revision,
					"setStanding",
					&["browser retained".into()],
				)
				.await
				.unwrap()
				.submit()
				.await
				.unwrap();
		}
		drop(workspace);
		opened.close().await.unwrap();
		drop(opened);
		host.close(PendingWork::Cancel).await.unwrap();
	}
}
