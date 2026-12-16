//! Durable lifecycle scenarios over TCP. Each subject serves a first lifetime,
//! restarts the store, and checks what a cold reopen serves, so a failure
//! names one feature. One scenario runs every subject's reopen checks on a
//! single store to catch features that disturb each other.
use super::*;

/// Run one subject on its own `LocalSet` within the CapTP budget.
async fn within_budget(scenario: impl core::future::Future<Output = ()>) {
	tokio::task::LocalSet::new()
		.run_until(async {
			tokio::time::timeout(CAPTP_BUDGET, scenario)
				.await
				.expect("one lifecycle subject has a finite CapTP budget");
		})
		.await;
}

/// One served store lifetime: a Host attached to the store, the resource
/// published as `resource`, and a TCP session holding its use and control.
struct Lifetime {
	store: Store,
	host: Host,
	attachment: Attachment,
	client: crate::Session,
	server: crate::tcp::Server,
	runtime: crate::Runtime,
	serving: tokio::task::JoinHandle<Result<()>>,
	entry: Ref,
	root: Ref,
	control: Ref,
}
impl Lifetime {
	async fn start(store: Store, resource: Resource, prior: Option<LiveMarker>) -> Self {
		let host = Host::from_seed([8; 32]).unwrap();
		let attachment = store.attach(&host, vec![registration()]).unwrap();
		attachment.start_live(prior, 2).await.unwrap();
		let (use_ref, control) = attachment.restore(resource).await.unwrap();
		host.publish("resource", move || {
			let pair = vec![
				Argument::Reference(use_ref.clone()),
				Argument::Reference(control.clone()),
			];
			Box::new(move |_, _| Ok(Argument::List(pair.clone())))
		})
		.unwrap();
		let (client, server, runtime, serving) = connect(&host).await;
		let entry = client.fetch("resource").await.unwrap();
		let pair = client.send(&entry, "open", &[]).await.unwrap();
		let pair = pair.as_list().unwrap();
		let root = Ref::try_from(&pair[0]).unwrap();
		let control = Ref::try_from(&pair[1]).unwrap();
		Self {
			store,
			host,
			attachment,
			client,
			server,
			runtime,
			serving,
			entry,
			root,
			control,
		}
	}
	fn marker(&self) -> LiveMarker {
		self.attachment.live_marker().unwrap().unwrap()
	}
	/// End the session: the listener, the client runtime and the served
	/// connection.
	async fn disconnect(&mut self) {
		self.server.close().await.unwrap();
		self.runtime.close(PendingWork::Cancel).await.unwrap();
		(&mut self.serving).await.unwrap().unwrap();
	}
	/// End the session, then release storage through Host close.
	async fn close(mut self) {
		self.disconnect().await;
		self.release().await;
	}
	/// Close the Host, which retires the idle Loam borrows of an attachment
	/// still open, then release storage. The store closes once, and again as
	/// a no-op.
	async fn release(mut self) {
		self.host.close(PendingWork::Cancel).await.unwrap();
		assert!(self.attachment.inner().is_err());
		self.store.close().unwrap();
		drop(self.attachment);
		self.store.close().unwrap();
	}
}

/// The directory and resource encoding a cold reopen needs once the first
/// lifetime has closed its store.
struct Stored<E> {
	directory: Directory,
	engine: EngineFn<E>,
	saved: [u8; 99],
}
impl<E: Engine> Stored<E> {
	/// Create a store holding one resource and serve its first lifetime.
	async fn create(engine: EngineFn<E>) -> (Self, Lifetime) {
		let directory = Directory::new();
		let store = Store::open(
			engine(&directory.0, OpenMode::Create, 256 * 1024 * 1024),
			&[SCHEMA],
			Limits::default(),
		)
		.unwrap();
		let resource = store
			.create_resource(&dependencies::descriptor(), SCHEMA, 1, b"initial", 2)
			.unwrap();
		let saved = resource.encode();
		let first = Lifetime::start(store, resource, None).await;
		(
			Self {
				directory,
				engine,
				saved,
			},
			first,
		)
	}
	/// Reopen the closed store cold and serve the lifetime after `marker`.
	async fn reopen(&self, marker: LiveMarker) -> Lifetime {
		let store = Store::open(
			(self.engine)(&self.directory.0, OpenMode::Open, 256 * 1024 * 1024),
			&[SCHEMA],
			Limits::default(),
		)
		.unwrap();
		Lifetime::start(store, Resource::decode(self.saved), Some(marker)).await
	}
}

/// Derive the share the scenarios edit through, its durable name, and a
/// read-only sibling.
async fn share(lifetime: &Lifetime, policy: &Policy) -> (Ref, String, Ref) {
	let client = &lifetime.client;
	let terms = policy.value(&[10, 20], &[]).unwrap();
	let shared = client
		.send(&lifetime.root, "derive", &terms.derive_arguments(1, Scope::Object, 0))
		.await
		.unwrap();
	let shared = Ref::try_from(&shared).unwrap();
	let swiss = client
		.send(&shared, "durable-name", &[])
		.await
		.unwrap()
		.as_str()
		.unwrap()
		.to_owned();
	let read_only = client
		.send(
			&lifetime.root,
			"derive",
			&policy.value(&[10], &[]).unwrap().derive_arguments(2, Scope::Object, 0),
		)
		.await
		.unwrap();
	(shared, swiss, Ref::try_from(&read_only).unwrap())
}
fn set(text: &[u8]) -> Vec<Argument> {
	vec![
		Argument::Integer(1),
		Argument::String("set".to_owned()),
		Argument::Bytes(text.to_vec()),
	]
}
async fn control_revision(lifetime: &Lifetime) -> Vec<Argument> {
	let revision = crate::loam::control_revision(&lifetime.client.host(), &lifetime.control)
		.await
		.unwrap();
	vec![Argument::Bytes(revision.to_be_bytes().to_vec())]
}
/// Edit through the share, replay the exact receipt and refuse a conflicting
/// one, then pause and resume the root's control. The share serves the edit.
async fn edit_pause_resume(lifetime: &Lifetime, shared: &Ref, read_only: &Ref) {
	let client = &lifetime.client;
	assert!(client.send(read_only, "mutate", &set(b"denied")).await.is_err());
	let request = set(b"edited");
	assert_eq!(
		client.send(shared, "mutate", &request).await.unwrap().as_bytes(),
		Some(b"edited".as_slice())
	);
	assert_eq!(
		client.send(shared, "mutate", &request).await.unwrap().as_bytes(),
		Some(b"edited".as_slice()),
		"exact receipt replay"
	);
	assert!(client.send(shared, "mutate", &set(b"conflict")).await.is_err());
	client
		.send(&lifetime.control, "pause", &control_revision(lifetime).await)
		.await
		.unwrap();
	assert!(client.send(shared, "get", &[]).await.is_err());
	client
		.send(&lifetime.control, "resume", &control_revision(lifetime).await)
		.await
		.unwrap();
	assert_text(client, shared, b"edited").await;
}

/// Create, share, edit, pause and resume, then restart and reopen cold: the
/// shared name, the edit and its receipt survive, and the live lifetime
/// changes while its marker stays.
pub(super) async fn create_share_edit_restart_and_cold_reopen<E: Engine>(engine: EngineFn<E>) {
	within_budget(async {
		let policy = dependencies::descriptor();
		let (stored, mut first) = Stored::create(engine).await;
		let client = &first.client;
		assert!(client.send(&first.root, "panic", &[]).await.is_err());
		let failures = first.host.take_failures().unwrap();
		assert_eq!(failures.len(), 1);
		assert_eq!(failures[0].operation, "loam-content.invoke-panic");
		assert_eq!(failures[0].primary_message, "application panic stays inside Rust");
		assert_text(client, &first.root, b"initial").await;
		let (shared, swiss, read_only) = share(&first, &policy).await;
		assert_text(client, &read_only, b"initial").await;
		edit_pause_resume(&first, &shared, &read_only).await;
		let marker = first.marker();
		let incarnation = first.attachment.live_incarnation().unwrap().unwrap();
		// A closed attachment releases its storage use before Host close.
		first.disconnect().await;
		first.attachment.close().await.unwrap();
		first.release().await;

		let second = stored.reopen(marker).await;
		let client = &second.client;
		let reopened = client.fetch(&swiss).await.unwrap();
		assert_text(client, &reopened, b"edited").await;
		assert_eq!(
			client
				.send(&reopened, "mutate", &set(b"edited"))
				.await
				.unwrap()
				.as_bytes(),
			Some(b"edited".as_slice()),
			"durable mutation receipt survives restart"
		);
		assert_eq!(second.attachment.live_marker().unwrap(), Some(marker));
		assert_ne!(second.attachment.live_incarnation().unwrap(), Some(incarnation));
		second.close().await;
	})
	.await;
}

/// Authored fields and callback context survive restart, and a live
/// reference from the first lifetime expires with it.
pub(super) async fn fields_survive_restart_and_live_references_expire<E: Engine>(engine: EngineFn<E>) {
	within_budget(async {
		let policy = dependencies::descriptor();
		let (stored, first) = Stored::create(engine).await;
		let (shared, _, read_only) = share(&first, &policy).await;
		let (field_name, initial_context) = fields::exercise(
			&first.client,
			&first.root,
			&read_only,
			&shared,
			&first.control,
			&first.entry,
		)
		.await;
		fields::live(&first.client, &first.root, &first.entry).await;
		let marker = first.marker();
		first.close().await;

		let second = stored.reopen(marker).await;
		fields::reopen(&second.client, &second.root, &field_name, &initial_context).await;
		fields::expired_live(&second.client, &second.root).await;
		second.close().await;
	})
	.await;
}

/// Access issued from the root's control, and its inventory pages, survive
/// restart.
pub(super) async fn issued_access_inventory_survives_restart<E: Engine>(engine: EngineFn<E>) {
	within_budget(async {
		let policy = dependencies::descriptor();
		let (stored, first) = Stored::create(engine).await;
		let name = inventory::exercise(&first.client, &first.control, &policy).await;
		let marker = first.marker();
		first.close().await;

		let second = stored.reopen(marker).await;
		inventory::reopen(&second.client, &second.control, &policy, &name).await;
		second.close().await;
	})
	.await;
}

/// Managed children, their controls and revocation survive restart.
pub(super) async fn managed_children_survive_restart<E: Engine>(engine: EngineFn<E>) {
	within_budget(async {
		let policy = dependencies::descriptor();
		let (stored, first) = Stored::create(engine).await;
		// The shared management trace derives at the root's third sequence, after
		// the share and its read-only sibling.
		share(&first, &policy).await;
		let name = management::exercise(&first.client, &first.root, &first.control, &policy).await;
		let marker = first.marker();
		first.close().await;

		let second = stored.reopen(marker).await;
		management::reopen(&second.client, &second.root, &policy, &name).await;
		second.close().await;
	})
	.await;
}

/// Direct wire requests obey the persisted policy descriptor in both lifetimes.
pub(super) async fn persisted_descriptor_binds_requests_after_restart<E: Engine>(engine: EngineFn<E>) {
	within_budget(async {
		let policy = dependencies::descriptor();
		let (stored, first) = Stored::create(engine).await;
		dependencies::exercise(&first.client, &first.root, &first.control, &policy).await;
		let marker = first.marker();
		first.close().await;

		let second = stored.reopen(marker).await;
		dependencies::exercise(&second.client, &second.root, &second.control, &policy).await;
		second.close().await;
	})
	.await;
}
