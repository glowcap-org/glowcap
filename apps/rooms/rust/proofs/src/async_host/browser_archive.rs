//! Archive admission and history reads execute inside the linked Wasm.
use glowcap::{Argument, PendingWork, Runtime, RuntimeConfig, Session};
use rooms_application::archive::{
	Access, Body, ConversationKind, Coordinates, Facet, Filter, LineState, Record,
	index::{Index, Page},
	recording::Message,
	shares,
};
use rooms_browser::platform::Platform;
use rooms_glowcap::client::{Client, archive::Archive as ClientArchive};
use rooms_runtime::{
	archive::session::{Destination, SessionArchive},
	archive::{Archive, Backend},
};
use std::rc::Rc;

pub(super) struct Memory {
	index: Index,
	shares: shares::Ledger,
}
impl Memory {
	pub(super) fn new() -> Self {
		Self {
			index: Index::new(32).unwrap(),
			shares: Default::default(),
		}
	}
}
impl Backend for Memory {
	async fn put(&mut self, record: Record) -> Result<u64, rooms_runtime::Error> {
		let revision = self.index.revision() + 1;
		self.index
			.apply(revision, record)
			.map_err(|e| rooms_runtime::Error::invalid(e.to_string()))?;
		Ok(revision)
	}
	async fn read(&mut self, filter: &Filter, after: u64, limit: usize) -> Result<Page, rooms_runtime::Error> {
		self.index
			.read(filter, after, limit)
			.map_err(|e| rooms_runtime::Error::invalid(e.to_string()))
	}
	fn durable_shares(&self) -> bool {
		true
	}
	async fn active_shares(&mut self) -> Result<Vec<shares::Share>, rooms_runtime::Error> {
		Ok(self
			.shares
			.records()
			.map_err(|e| rooms_runtime::Error::invalid(e.to_string()))?
			.filter(|s| !s.revoked())
			.cloned()
			.collect())
	}
	async fn change_share(&mut self, command: shares::Command) -> Result<shares::Change, rooms_runtime::Error> {
		self.shares
			.apply::<String>(command, |_| Ok(()))
			.map_err(|e| rooms_runtime::Error::invalid(format!("{e:?}")))
	}
}
fn record() -> Record {
	Record::new(
		Coordinates {
			source: "wasm".into(),
			generation: "one".into(),
			id: "line".into(),
		},
		"directory".into(),
		Body::Line {
			conversation_kind: ConversationKind::Room,
			conversation: "garden".into(),
			from: "browser".into(),
			text: "kept by the shared worker".into(),
			mine: false,
			at: 1,
			order: 1,
			state: LineState::Present,
			attachments: vec![],
			previews: Default::default(),
			links: Default::default(),
			filing: None,
		},
	)
	.unwrap()
}
async fn offered(
	session: &Session,
	client: &Client<Platform>,
	name: &str,
	reference: glowcap::Ref,
) -> ClientArchive<Platform> {
	let publication = session.publish(name, move |_, _| Ok(reference.clone().into())).unwrap();
	let root = client.session().fetch(name).await.unwrap();
	let Argument::Reference(reference) = client.session().send(&root, "root", &[]).await.unwrap() else {
		panic!("archive reference")
	};
	session.release(&publication).unwrap();
	ClientArchive::new(client.clone(), reference)
}
pub async fn exercise(client: &Client<Platform>, accepted: &Session) {
	let platform = client.platform().clone();
	exercise_backend(client, accepted, Memory::new()).await;
	if js_sys::Reflect::has(&js_sys::global(), &"indexedDB".into()).unwrap() {
		let database = rooms_browser::storage::Database::open().await.unwrap();
		exercise_backend(client, accepted, rooms_browser::storage::Archive::new(database.clone())).await;
		let mut archive = rooms_browser::storage::Archive::new(database.clone());
		archive
			.clear_source(record().coordinates().source.clone())
			.await
			.unwrap();
		assert!(archive.read(&Filter::default(), 0, 1).await.unwrap().records.is_empty());
		database.close().await;
	}

	let runtime = Rc::new(Runtime::open(RuntimeConfig::connectors([])).await.unwrap());
	let (owner, worker) = SessionArchive::new(platform.clone(), runtime.clone(), Memory::new());
	let task = tokio::task::spawn_local(worker.run());
	owner
		.record_message(
			Destination::Device,
			&"wasm".into(),
			&Message {
				generation: Some(&"one".into()),
				kind: ConversationKind::Direct,
				directory: &"directory".into(),
				conversation: &"garden".into(),
				nick: "alice",
				from: "browser",
				text: "kept by the shared worker",
				previews: &Default::default(),
				links: &Default::default(),
				system: false,
				line: rooms_application::room::message::LineId::new(1),
				change: rooms_application::room::message::ChangeKind::Said,
				at: 1,
				filing: &Default::default(),
			},
			vec![],
		)
		.unwrap()
		.unwrap()
		.completion
		.wait()
		.await
		.unwrap();
	let live = ClientArchive::local(
		runtime.host().clone(),
		platform,
		owner.local_reader(runtime.host(), Filter::default()).unwrap(),
	);
	let child = live.narrow(&Filter::default(), Access::Read).await.unwrap();
	assert_eq!(child.read_all(&Filter::default()).await.unwrap().len(), 1);
	assert_eq!(live.read_all(&Filter::default()).await.unwrap().len(), 1);
	// Narrowing and releasing still spends the archive's lifetime mint budget,
	// which the reader itself and the child above have already drawn on.
	for _ in 2..rooms_application::archive::request::MAX_FACETS_PER_SESSION {
		drop(live.narrow(&Filter::default(), Access::Read).await.unwrap());
	}
	assert!(live.narrow(&Filter::default(), Access::Read).await.is_err());

	let report = owner.close().await.unwrap();
	assert_eq!(report.lost_replies, 0);
	assert_eq!(task.await.unwrap(), report);
	assert!(live.read_all(&Filter::default()).await.is_err());
	assert!(child.read_all(&Filter::default()).await.is_err());
	drop((live, child, owner));
	runtime.close(PendingWork::Cancel).await.unwrap();
}

async fn exercise_backend<B: Backend + 'static>(client: &Client<Platform>, accepted: &Session, backend: B) {
	let platform = client.platform().clone();
	let (archive, worker) = Archive::new(platform, backend);
	let hosted = offered(
		accepted,
		client,
		"wasm-archive",
		archive
			.receiver()
			.spawn(accepted, Facet::new(Filter::default(), Access::ReadWrite).unwrap())
			.unwrap(),
	)
	.await;
	let task = tokio::task::spawn_local(worker.run());
	hosted.put(&record()).await.unwrap();
	assert_eq!(hosted.read_all(&Filter::default()).await.unwrap().len(), 1);
	archive.close().await.unwrap();
	task.await.unwrap();
	drop(hosted);
}
