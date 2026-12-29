//! A restart settles each room upload nobody saw finish, so the room takes the
//! next upload without restoring a file facet the previous Host owned.
use super::{requests::coordinate, *};
use managed::{Bootstrap, BootstrapOptions};
use rooms_application::content::session::{uploads::Kind, workspace::Connection};

#[cfg(all(test, not(target_arch = "wasm32")))]
#[tokio::test]
async fn restart_settles_an_unseen_room_upload_and_admits_the_next() {
	run().await;
}

fn workspace(files: u64) -> Intent {
	Intent::decode(&serde_json::json!({
		"version":1, "directories":[{"id":"directory","access":key::<custody::DirectoryAccess>(),"home":true,"nick":"peer","nickAllocation":"exact","standing":null}],
		"conversations":[{"kind":"room","id":"room","directory":"directory","name":"room","access":null,"files":coordinate(custody::Role::RoomFiles, files).key,"lines":[],"control":null,"reconnect":"manual","standing":null,"draft":""}],
		"invitations":[],"active":"room","standing":"","ignored":[],"keepHistory":true,"connection":"relay","archive":null,"archiveControl":null,"operators":[],"peering":[]
	}).to_string()).unwrap()
}

pub(super) async fn run() {
	tokio::task::LocalSet::new()
		.run_until(async {
			environment::within(10_000, async {
				let database = Database::new("upload-restart");
				let schemas = managed::schemas();
				let mut limits = crate::session_storage::limits_for(
					24,
					8,
					loam::ValueBounds {
						values: 512,
						capabilities: 8,
						bytes: 65536,
						..Default::default()
					},
				);
				limits.pending_bytes = limits.call_bytes * limits.max_operations;
				limits.ingress_bytes = limits.pending_bytes;
				limits.max_leases *= limits.max_operations;
				limits.cache_slots = 3 * (limits.record_capacity + 2) + 5;
				limits.resident_bytes = limits.cache_slots * limits.record_bytes;
				let persisted = Rc::new(Cell::new(Bootstrap {
					seed: [161; 32],
					store_identity: [162; 16],
					owner_identity: [163; 16],
					anchor: None,
				}));
				for fresh in [true, false] {
					let store = database.open(fresh, &schemas, limits).await;
					let host = Host::from_seed(persisted.get().seed).unwrap();
					let mut opened = persisted
						.get()
						.open(
							store,
							host.clone(),
							Platform::default(),
							BootstrapOptions {
								reply_bytes: std::num::NonZeroUsize::new(65536).unwrap(),
								live_capacity: 64,
								initial_connection: Connection::Relay,
								count_stored: cfg!(target_arch = "wasm32"),
								publish_original: true,
							},
							{
								let persisted = persisted.clone();
								move |next| {
									persisted.set(next);
									std::future::ready(Ok(()))
								}
							},
						)
						.await
						.unwrap();
					let access = opened.access().unwrap().clone();
					// Each lifetime's file facet is live and answers every call with
					// nothing, so an upload's pipeline ends at its first attach
					// without an outcome. That pipeline never reads its source, so
					// the session's own durable branch stands in for the file.
					let facet = host.spawn(|_, _| Ok(Argument::Void)).unwrap();
					let files = if fresh { 1 } else { 2 };
					if fresh {
						opened
							.session()
							.import(coordinate(custody::Role::DirectoryAccess, 1), access.clone(), None)
							.await
							.unwrap();
					}
					opened
						.session()
						.import(coordinate(custody::Role::RoomFiles, files), facet.clone(), None)
						.await
						.unwrap();
					opened.session().replace_workspace(&workspace(files)).await.unwrap();
					// The batch the previous Host left open cannot exclude this one:
					// its facet was saved under a lifetime that has ended.
					let id = if fresh { "before-restart" } else { "after-restart" };
					let (args, _) = super::uploads::request(&host, &access, &access, id, Kind::Post, true).await;
					assert_eq!(
						mutate(&host, &access, "sendFiles", &args).await.unwrap().as_str(),
						Some("pending")
					);
					assert_eq!(finished(&host, &access, id, &access).await.as_str(), Some("unknown"));
					// A batch this Host left open still excludes the next one on
					// the same facet.
					let (args, _) =
						super::uploads::request(&host, &access, &access, "excluded", Kind::Post, true).await;
					let excluded = mutate(&host, &access, "sendFiles", &args).await.unwrap_err();
					assert!(
						excluded.to_string().contains("unresolved upload batch"),
						"an open batch of this lifetime excludes the next: {excluded}"
					);
					opened.close().await.unwrap();
					drop(opened);
					host.close(PendingWork::Cancel).await.unwrap();
				}
				database.remove();
			})
			.await
			.expect("upload restart deadline");
		})
		.await;
}
