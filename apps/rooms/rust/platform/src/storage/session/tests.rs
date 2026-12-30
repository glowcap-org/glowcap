//! Physical bootstrap boundaries: prepared absence, confirmed identity and
//! exclusive metadata custody are exercised through the process storage owner.
use super::*;
use glowcap::{
	ErrorKind, PendingWork,
	loam::{
		Call, Content, Graph, GraphPage, Invocation, Method, OpenMode, PageSchema, Registration, Requirement, Retry,
		Sqlite, ValueBounds,
	},
};
use rooms_application::content::{
	permissions::Permission,
	session::{custody::MAX_EFFECTS, records},
};
use rooms_runtime::session::managed::{self, StartupAnchor};

fn limits() -> Limits {
	let mut limits = managed::storage_limits(
		24,
		24,
		8,
		32,
		ValueBounds::default(),
		ValueBounds {
			values: 512,
			capabilities: 8,
			bytes: 65536,
			..Default::default()
		},
	)
	.unwrap();
	limits.forward_reply_bytes = 65536;
	limits.pending_bytes = limits.call_bytes * limits.max_operations;
	limits.ingress_bytes = limits.pending_bytes;
	limits.max_leases *= limits.max_operations;
	limits.cache_slots = 3 * (limits.record_capacity + 2) + 5;
	limits.resident_bytes = limits.cache_slots * limits.record_bytes;
	limits
}
fn path(label: &str) -> rooms_testing::scratch::Scratch {
	rooms_testing::scratch::Scratch::new(&format!("bootstrap-{label}"))
}

#[test]
fn inspection_cannot_initialize_a_session() {
	let path = path("existing");
	assert!(Prepared::existing(&path).is_err());
	assert!(!path.join(METADATA).exists());
	drop(Prepared::open(&path).unwrap());
	assert!(Prepared::existing(&path).is_err());
	assert!(!path.join(STORE).exists());
}

#[tokio::test]
async fn inspection_cannot_issue_the_first_public_branch() {
	rooms_testing::local_set::run(async {
		let path = path("unpublished");
		let prepared = Prepared::open(&path).unwrap();
		let store = prepared.store(limits(), 32 * 1024 * 1024).unwrap();
		let host = Host::from_seed_with_options(prepared.seed(), rooms_glowcap::host_options()).unwrap();
		let interrupted = prepared
			.bootstrap
			.open(
				store,
				host.clone(),
				HostPlatform,
				BootstrapOptions {
					reply_bytes: NonZeroUsize::new(limits().forward_reply_bytes).unwrap(),
					live_capacity: 128,
					initial_connection: rooms_application::content::session::workspace::Connection::Relay,
					count_stored: false,
					publish_original: true,
				},
				|bootstrap| {
					persist(&prepared.directory, bootstrap).unwrap();
					std::future::ready(if bootstrap.anchor.is_some_and(|anchor| anchor.marker.is_some()) {
						Err(loam::refusal("interrupted after persisting the live marker"))
					} else {
						Ok(())
					})
				},
			)
			.await;
		assert!(interrupted.is_err());
		host.close(PendingWork::Cancel).await.unwrap();
		drop(prepared);
		let existing = Prepared::existing(&path).unwrap();
		for _ in 0..2 {
			let host = Host::from_seed_with_options(existing.seed(), rooms_glowcap::host_options()).unwrap();
			let error = existing
				.released(&host, limits(), 32 * 1024 * 1024)
				.await
				.err()
				.expect("inspection issued access");
			assert!(
				error.to_string().contains("unconfirmed public session branch"),
				"{error}"
			);
			host.close(PendingWork::Cancel).await.unwrap();
		}
	})
	.await;
}

/// Adds a provenance page whose body does not parse, as damage to a stopped
/// store would leave it.
struct Damage;
impl Content for Damage {
	fn requirement(&self, _: Invocation<'_>) -> Result<Requirement> {
		Requirement::new(&[Permission::ManageCustody.key()], &[])
	}
	fn invoke(&self, call: &mut Call<'_>, input: Invocation<'_>) -> Result<glowcap::Argument> {
		// The page header: its schema, version, position, and count.
		let mut payload = records::PROVENANCE.id.to_be_bytes().to_vec();
		for field in [rooms_application::content::session::VERSION, 0, 1] {
			payload.extend(field.to_be_bytes());
		}
		payload.push(b'{');
		let mut pages: Vec<_> = input.graph.unwrap().iter().map(GraphPage::Keep).collect();
		pages.push(GraphPage::Write {
			schema: PageSchema {
				id: records::PROVENANCE.id,
				version: records::PROVENANCE.version,
			},
			payload: &payload,
			fields: &[],
		});
		call.replace_graph(input.payload, &pages)?;
		Ok(glowcap::Argument::Void)
	}
}

/// A bot's data is deleted once this check answers clear, and no open has read
/// the store first.
#[tokio::test]
async fn a_stopped_session_with_unreadable_origins_is_not_clear() {
	rooms_testing::local_set::run(async {
		let path = path("damaged");
		let prepared = Prepared::open(&path).unwrap();
		let seed = prepared.seed();
		let connect = || Host::from_seed_with_options(seed, rooms_glowcap::host_options()).unwrap();
		let host = connect();
		let mut session = prepared
			.start(host.clone(), limits(), CAPACITY, 128, |_| (), std::future::pending())
			.await
			.unwrap()
			.unwrap();
		session.opened.close().await.unwrap();
		drop(session);
		host.close(PendingWork::Cancel).await.unwrap();

		let prepared = Prepared::existing(&path).unwrap();
		let host = connect();
		let state = prepared.released(&host, limits(), CAPACITY).await.unwrap();
		assert!(matches!(state, managed::ReleaseState::Clear));
		host.close(PendingWork::Cancel).await.unwrap();

		let host = connect();
		let mut store = prepared.store(limits(), CAPACITY).unwrap();
		let mut attachment = store
			.attach(
				&host,
				vec![Registration {
					schema: records::WORKSPACE.id,
					version: records::WORKSPACE.version,
					methods: vec![Method {
						verb: "damage".into(),
						retry: Retry::Idempotent,
					}],
					graph: Some(Graph {
						schemas: records::SCHEMAS
							.iter()
							.map(|schema| PageSchema {
								id: schema.id,
								version: schema.version,
							})
							.collect(),
						requirement_verbs: Vec::new(),
						max_pages: 8,
						max_payload_bytes: 64 * 1024,
						max_edges: 32,
					}),
					content: Box::new(Damage),
				}],
			)
			.unwrap();
		let (root, _) = attachment
			.restore(prepared.bootstrap.anchor.unwrap().resource)
			.await
			.unwrap();
		host.send(&root, "damage", &[]).await.unwrap();
		drop(root);
		attachment.close().await.unwrap();
		store.close().unwrap();
		host.close(PendingWork::Cancel).await.unwrap();

		let host = connect();
		let refused = prepared.released(&host, limits(), CAPACITY).await;
		assert!(refused.is_err(), "a store this build cannot read was called clear");
		host.close(PendingWork::Cancel).await.unwrap();
	})
	.await;
}

const CAPACITY: usize = 12 * 1024 * 1024;

/// Fill the session's store until it refuses a record a page would hold.
/// Keep the session's own records and publication intact for the next open.
fn fill_session_store(prepared: &Prepared) -> u64 {
	let mut store = prepared.store(limits(), CAPACITY).unwrap();
	let policy = rooms_glowcap::policy::descriptor().unwrap();
	let schema = schemas()[0];
	let mut payload = vec![0; schema.max_payload];
	for _ in 0..=CAPACITY / 4096 {
		if let Err(error) =
			store.create_resource(&policy, schema, rooms_application::content::session::KIND, &payload, 0)
		{
			assert_eq!(error.code(), loam::UNCHANGED);
			assert!(error.message().unwrap().contains("StorageCapacity"));
			// A large refusal can still leave many free SQLite pages.
			if payload.len() > 4096 {
				payload.truncate(payload.len() / 2);
				continue;
			}
			let full = store.record_bytes().unwrap();
			assert!(full >= COLLECTION_GROWTH_BYTES);
			store.close().unwrap();
			return full;
		}
	}
	panic!("session exceeded its configured capacity");
}

#[tokio::test]
async fn session_bootstrap_preserves_private_identity_and_content_across_physical_restart() {
	rooms_testing::local_set::run(async {
		let path = path("restart");
		let prepared = Prepared::open(&path).unwrap();
		let seed = prepared.seed();
		assert!(Prepared::open(&path).is_err(), "private metadata has one writer");
		// Crash after metadata and Store opening, before committing a root.
		let store_path = path.join(STORE);
		std::fs::create_dir(&store_path).unwrap();
		let mut store = Store::open(
			Sqlite {
				path: store_path,
				identity: prepared.bootstrap.store_identity,
				mode: OpenMode::Bootstrap,
				capacity_bytes: 32 * 1024 * 1024,
			},
			&schemas(),
			limits(),
		)
		.unwrap();
		let policy = rooms_glowcap::policy::descriptor().unwrap();
		let mut staged = store
			.stage_resource(
				&policy,
				schemas()[0],
				rooms_application::content::session::KIND,
				&managed::initial_payload(rooms_application::content::session::workspace::Connection::Relay).unwrap(),
				4,
				prepared.bootstrap.owner_identity,
			)
			.unwrap();
		let abandoned = staged.resource().encode();
		persist(
			&prepared.directory,
			Bootstrap {
				anchor: Some(StartupAnchor {
					resource: staged.resource(),
					marker: None,
				}),
				..prepared.bootstrap
			},
		)
		.unwrap();
		staged.abort().unwrap();
		store.close().unwrap();
		drop((staged, store, prepared));
		let mut original = None;
		let mut committed_anchor = None;
		let mut full = 0;
		for reopening in [false, true] {
			let prepared = Prepared::open(&path).unwrap();
			if reopening {
				full = fill_session_store(&prepared);
			}
			assert_eq!(prepared.seed(), seed);
			let heard = std::cell::RefCell::new(Vec::new());
			let host = Host::from_seed_with_options(seed, rooms_glowcap::host_options()).unwrap();
			let mut session = prepared
				.start(
					host.clone(),
					limits(),
					CAPACITY,
					128,
					|recovery| heard.borrow_mut().push(recovery),
					std::future::pending(),
				)
				.await
				.unwrap()
				.unwrap();
			match heard.into_inner().as_slice() {
				[] => assert!(!reopening, "a full store opened without a startup collection"),
				[Recovery::Collecting(bytes)] => assert_eq!((reopening, *bytes), (true, full)),
				other => panic!("{other:?}"),
			}
			let anchor = session.opened.anchor();
			assert_ne!(
				anchor.resource.encode(),
				abandoned,
				"aborted names cannot alias a fresh incarnation"
			);
			if let Some(prior) = committed_anchor {
				assert_eq!(anchor.encode(), prior, "confirmed private root is restored exactly");
			} else {
				committed_anchor = Some(anchor.encode());
			}
			let link = session
				.opened
				.publish(&glowcap::Locator::bare("iroh", "bootstrap-test"))
				.await
				.unwrap();
			if let Some(prior) = &original {
				assert_eq!(&link, prior);
			} else {
				original = Some(link);
			}
			let workspace = session.opened.workspace().unwrap();
			if reopening {
				let snapshot = workspace.snapshot().await.unwrap();
				assert_eq!(snapshot.intent.standing.text().as_str(), Some("still here"));
			} else {
				// Each change past the effects a session keeps drops the oldest
				// one, and its commit deletes that page.
				for i in 0..2 * MAX_EFFECTS {
					let standing = if i % 2 == 0 { "away" } else { "still here" };
					let snapshot = workspace.snapshot().await.unwrap();
					workspace
						.prepare_command(
							&format!("standing-{i}"),
							snapshot.revision,
							"setStanding",
							&[standing.into()],
						)
						.await
						.unwrap()
						.submit()
						.await
						.unwrap();
				}
			}
			drop(workspace);
			session.opened.close().await.unwrap();
			drop(session);
			host.close(PendingWork::Cancel).await.unwrap();
		}
		let prepared = Prepared::open(&path).unwrap();
		let mut collected = prepared.store(limits(), CAPACITY).unwrap();
		// The filler resources have rooted endpoints, so the startup sweep
		// keeps them. The changes left it nothing: they hold less than one
		// more record.
		let remaining = collected.record_bytes().unwrap();
		assert!(
			(COLLECTION_GROWTH_BYTES..full + limits().record_bytes as u64).contains(&remaining),
			"{remaining} of {full} bytes"
		);
		// The store was full for every one of those changes, and still is.
		let Err(refused) = collected.create_resource(
			&rooms_glowcap::policy::descriptor().unwrap(),
			schemas()[0],
			rooms_application::content::session::KIND,
			&[0; 4096],
			0,
		) else {
			panic!("the store took a new resource");
		};
		assert_eq!(refused.code(), loam::UNCHANGED);
		assert!(refused.message().unwrap().contains("StorageCapacity"));
		collected.close().unwrap();
		drop(prepared);
		// A startup collection that fails is told, and the session opens on
		// the records as they are.
		let mut failing = Prepared::open(&path).unwrap();
		failing.collection_steps = 0;
		let host = Host::from_seed_with_options(seed, rooms_glowcap::host_options()).unwrap();
		let heard = std::cell::RefCell::new(Vec::new());
		let mut session = failing
			.start(
				host.clone(),
				limits(),
				CAPACITY,
				128,
				|recovery| heard.borrow_mut().push(recovery),
				std::future::pending(),
			)
			.await
			.unwrap()
			.unwrap();
		assert!(
			matches!(
				heard.into_inner().as_slice(),
				[Recovery::Collecting(bytes), Recovery::Failed(_)] if *bytes == remaining
			),
			"a failed startup collection went untold"
		);
		session.opened.close().await.unwrap();
		drop(session);
		host.close(PendingWork::Cancel).await.unwrap();
		// A stop that arrives during startup collection refuses the start.
		let host = Host::from_seed_with_options(seed, rooms_glowcap::host_options()).unwrap();
		let stopped = Prepared::open(&path)
			.unwrap()
			.start(host.clone(), limits(), CAPACITY, 128, |_| (), std::future::ready(()))
			.await
			.unwrap();
		assert!(stopped.is_none(), "a stopped startup collection opened a session");
		// A stop outranks a collection that also failed, and the cause is still told.
		let mut failing = Prepared::open(&path).unwrap();
		failing.collection_steps = 0;
		let heard = std::cell::RefCell::new(Vec::new());
		let stopped = failing
			.start(
				host.clone(),
				limits(),
				CAPACITY,
				128,
				|recovery| heard.borrow_mut().push(recovery),
				std::future::ready(()),
			)
			.await
			.unwrap();
		assert!(stopped.is_none(), "a stop was lost behind a failed collection");
		assert!(
			matches!(
				heard.into_inner().as_slice(),
				[Recovery::Collecting(_), Recovery::Failed(_)]
			),
			"the failed collection went untold"
		);
		host.close(PendingWork::Cancel).await.unwrap();
		let prepared = Prepared::open(&path).unwrap();
		// Known absence after a confirmed live marker must never create another
		// owner. Preserve the exact failed metadata for the operator to inspect.
		let broken = Bootstrap {
			anchor: Some(StartupAnchor {
				resource: loam::Resource::decode(abandoned),
				marker: prepared.bootstrap.anchor.unwrap().marker,
			}),
			..prepared.bootstrap
		};
		persist(&prepared.directory, broken).unwrap();
		drop(prepared);
		let prepared = Prepared::open(&path).unwrap();
		let host = Host::from_seed(seed).unwrap();
		let error = prepared
			.start(
				host.clone(),
				limits(),
				32 * 1024 * 1024,
				128,
				|_| (),
				std::future::pending(),
			)
			.await
			.err()
			.expect("confirmed absence refuses");
		assert!(
			matches!(error, rooms_runtime::Error::Captp(ref error) if error.kind() == ErrorKind::NotFound),
			"{error:?}"
		);
		assert_eq!(
			read(&path.join(METADATA), Bootstrap::BYTES).unwrap().unwrap(),
			broken.encode()
		);
		host.close(PendingWork::Cancel).await.unwrap();
	})
	.await;
}

#[test]
fn session_bootstrap_refuses_retired_documents_and_an_orphan_store() {
	let path = path("refusal");
	std::fs::create_dir_all(&path).unwrap();
	std::fs::write(path.join("grants.json"), b"{}").unwrap();
	assert!(Prepared::open(&path).is_err());
	assert!(!path.join(METADATA).exists());
	std::fs::remove_file(path.join("grants.json")).unwrap();
	std::fs::create_dir(path.join(STORE)).unwrap();
	assert!(Prepared::open(&path).is_err());
	assert!(!path.join(METADATA).exists());
}

#[test]
fn session_bootstrap_refuses_lmdb_without_changing_private_metadata_or_store() {
	for name in ["data.mdb", "lock.mdb"] {
		let path = path(name);
		let prepared = Prepared::open(&path).unwrap();
		let metadata = std::fs::read(path.join(METADATA)).unwrap();
		drop(prepared);
		std::fs::create_dir(path.join(STORE)).unwrap();
		let database = path.join(STORE).join(name);
		std::fs::write(&database, b"existing LMDB bytes").unwrap();
		let error = match Prepared::open(&path) {
			Ok(_) => panic!("retired LMDB storage must be refused before opening SQLite"),
			Err(error) => error.to_string(),
		};
		assert!(error.contains("retired storage"), "{error}");
		assert!(error.contains(&path.display().to_string()), "{error}");
		assert!(error.contains("back up the entire session directory"), "{error}");
		assert_eq!(std::fs::read(path.join(METADATA)).unwrap(), metadata);
		assert_eq!(std::fs::read(database).unwrap(), b"existing LMDB bytes");
		assert!(!path.join(STORE).join("loam.sqlite").exists());
	}
}
