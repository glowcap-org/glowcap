use super::*;
use crate::archive::BlobAccess;
use glowcap::{Argument, Resolver};
use rooms_application::{
	archive::{index::Page, recording::Message},
	files::CHUNK_BYTES,
	room::message::{ChangeKind, LineId},
};
use std::path::Path;
use tokio::sync::Notify;

struct Delayed {
	inner: FileArchive,
	started: Rc<Notify>,
	release: Rc<Notify>,
	first: bool,
}
impl Backend for Delayed {
	fn retains_blobs(&self) -> bool {
		true
	}
	fn blob_access(&self) -> impl BlobAccess + use<> {
		self.inner.blob_access()
	}
	async fn put(&mut self, record: Record) -> Result<u64, rooms_runtime::Error> {
		if self.first {
			self.first = false;
			self.started.notify_one();
			self.release.notified().await;
		}
		self.inner.put(record).await
	}
	async fn put_files<S: Source>(&mut self, record: Record, files: &[S]) -> Result<u64, rooms_runtime::Error> {
		let one = files[0].read(0, 1).await?;
		let again = files[0].read(0, 1).await?;
		assert_eq!(
			one.as_ref().as_ptr(),
			again.as_ref().as_ptr(),
			"local capture reads must share the retained allocation"
		);
		self.inner.put_with_files(record, files).await
	}
	async fn read(&mut self, filter: &Filter, after: u64, limit: usize) -> Result<Page, rooms_runtime::Error> {
		self.inner.read(filter, after, limit).await
	}
	async fn blob_reader(
		&mut self,
		facet: rooms_application::archive::Facet,
		digest: String,
	) -> Result<rooms_application::archive::blobs::Reader, rooms_runtime::Error> {
		self.inner.blob_reader(facet, digest).await
	}
	async fn read_blob(
		&mut self,
		reader: rooms_application::archive::blobs::Reader,
		offset: u64,
		maximum: usize,
	) -> Result<Vec<u8>, rooms_runtime::Error> {
		self.inner.read_blob(reader, offset, maximum).await
	}
}
fn admit(owner: &SessionArchive, id: u64, files: Vec<File<HostPlatform>>) -> Recording {
	admit_to(owner, Destination::Device, id, files)
}
fn admit_to(owner: &SessionArchive, destination: Destination, id: u64, files: Vec<File<HostPlatform>>) -> Recording {
	admit_as(owner, destination, id, ChangeKind::Said, files)
}
fn admit_as(
	owner: &SessionArchive,
	destination: Destination,
	id: u64,
	change: ChangeKind,
	files: Vec<File<HostPlatform>>,
) -> Recording {
	owner
		.record_message(
			destination,
			&"capture-source".into(),
			&Message {
				generation: Some(&"capture-generation".into()),
				kind: ConversationKind::Room,
				directory: &"capture-directory".into(),
				conversation: &"capture".into(),
				nick: "alice",
				from: "bob",
				text: "captured",
				previews: &Default::default(),
				links: &Default::default(),
				system: false,
				line: LineId::new(id),
				change,
				at: 123,
				filing: &Default::default(),
			},
			files,
		)
		.unwrap()
		.unwrap()
}
fn file(client: &Client<HostPlatform>, root: &Ref, size: usize) -> File<HostPlatform> {
	File::new(
		client.clone(),
		rooms_application::room::attachment::Attachment {
			description: FileDescription::new(
				format!("file-{size}"),
				"application/octet-stream".into(),
				size as u64,
				0,
				0,
			)
			.unwrap(),
			blob: root.clone(),
		},
	)
}
pub(super) async fn run(runtime: Rc<Runtime>, client: &Client<HostPlatform>, held: &Ref, path: &Path) {
	for target in [None, Some(held)] {
		survives(runtime.clone(), client, target, path).await;
	}
	pressure(runtime.clone(), client, path, false).await;
	pressure(runtime.clone(), client, path, true).await;
	stalled_source_leaves_reads_flowing(runtime.clone(), client, path).await;
	a_change_outlives_the_files_it_dropped(runtime.clone(), client, path).await;
	aborted(runtime, client, path).await;
	scoped_sources(client).await;
}

/// A source that never answers holds only its own line. Reads, and lines
/// admitted after it, are served while its bytes are outstanding. When the
/// source finally fails, its line lands without bytes rather than never.
///
/// Validated against the defect it guards: with the capture awaited on the
/// worker's own spine, the read below times out.
async fn stalled_source_leaves_reads_flowing(runtime: Rc<Runtime>, client: &Client<HostPlatform>, path: &Path) {
	let answer = Rc::new(RefCell::new(None::<Resolver>));
	let pending = answer.clone();
	let source_host = client.session().host();
	let root = client
		.session()
		.spawn(move |_, _| {
			*pending.borrow_mut() = Some(source_host.defer_turn().map_err(|e| e.to_string())?);
			Ok(Argument::Void)
		})
		.unwrap();
	let (owner, worker) = SessionArchive::new(
		rooms_platform::HostPlatform,
		runtime.clone(),
		FileArchive::open(path.join("capture-stall"), Options::default())
			.await
			.unwrap(),
	);
	let history = history(&owner, &runtime);
	let worker = tokio::task::spawn_local(worker.run());
	let stalled = admit(&owner, 801, vec![file(client, &root, CHUNK_BYTES)]);
	while answer.borrow().is_none() {
		tokio::task::yield_now().await;
	}
	let read = tokio::time::timeout(core::time::Duration::from_secs(2), history.read_all(&Filter::default()))
		.await
		.expect("a read is answered while a capture waits on its source")
		.unwrap();
	assert!(read.is_empty(), "the stalled line is not yet archived");
	let later = admit(&owner, 802, Vec::new()).completion.wait().await.unwrap();
	assert_eq!(later.revision, 1, "a later line lands ahead of the stalled one");
	answer
		.borrow_mut()
		.take()
		.unwrap()
		.break_with("the view holding this file is gone")
		.unwrap();
	let landed = stalled.completion.wait().await.unwrap();
	assert_eq!(
		landed.revision, 3,
		"the stalled line lands after its standing-free sibling"
	);
	let FileRecording::MetadataOnly(MetadataReason::SourceFailed(reason)) = landed.files else {
		panic!("a source that failed leaves its line archived without bytes");
	};
	assert!(reason.contains("the view holding this file is gone"), "{reason}");
	let kept = history.read_all(&Filter::default()).await.unwrap();
	let lines = kept
		.iter()
		.filter(|kept| matches!(kept.record.body(), rooms_application::archive::Body::Line { .. }))
		.count();
	assert_eq!(lines, 2, "both lines are archived, in the order their bytes landed");
	let report = owner.close().await.unwrap();
	assert_eq!(report.refused, 0);
	assert_eq!(report.metadata_only_recordings, 1);
	assert_eq!(worker.await.unwrap(), report);
	client.session().release(&root).unwrap();
}

/// A line its author withdrew, or refiled without its file, while the file was
/// still arriving stays as they left it, and does not wait for the bytes. One
/// whose words alone changed keeps its file, before the bytes land and after.
async fn a_change_outlives_the_files_it_dropped(runtime: Rc<Runtime>, client: &Client<HostPlatform>, path: &Path) {
	let answers = Rc::new(RefCell::new(Vec::<Resolver>::new()));
	let pending = answers.clone();
	let source_host = client.session().host();
	let root = client
		.session()
		.spawn(move |_, _| {
			pending
				.borrow_mut()
				.push(source_host.defer_turn().map_err(|e| e.to_string())?);
			Ok(Argument::Void)
		})
		.unwrap();
	let (owner, worker) = SessionArchive::new(
		rooms_platform::HostPlatform,
		runtime.clone(),
		FileArchive::open(path.join("capture-changed"), Options::default())
			.await
			.unwrap(),
	);
	let history = history(&owner, &runtime);
	let worker = tokio::task::spawn_local(worker.run());
	for (id, change, state) in [
		(811, ChangeKind::Withdrawn, LineState::Withdrawn),
		(812, ChangeKind::Refiled, LineState::Refiled),
	] {
		let held = answers.borrow().len();
		let first = admit(&owner, id, vec![file(client, &root, CHUNK_BYTES)]);
		while answers.borrow().len() == held {
			tokio::task::yield_now().await;
		}
		let changed = admit_as(&owner, Destination::Device, id, change, Vec::new());
		changed.completion.wait().await.unwrap();
		let landed = tokio::time::timeout(core::time::Duration::from_secs(2), first.completion.wait())
			.await
			.expect("a line that dropped its file does not wait for the bytes")
			.unwrap();
		assert_eq!(landed.files, FileRecording::NoFiles);
		let kept = history.read_all(&Filter::default()).await.unwrap();
		let states: Vec<_> = kept
			.iter()
			.filter(|kept| kept.record.coordinates().id.as_str() == Some(id.to_string().as_str()))
			.filter_map(|kept| match kept.record.body() {
				Body::Line { state, attachments, .. } => Some((*state, attachments.len())),
				Body::Standing { .. } => None,
			})
			.collect();
		assert_eq!(states, [(state, 0)]);
	}
	let held = answers.borrow().len();
	let first = admit(&owner, 813, vec![file(client, &root, 1)]);
	while answers.borrow().len() == held {
		tokio::task::yield_now().await;
	}
	let edit = || admit_as(&owner, Destination::Device, 813, ChangeKind::Edited, Vec::new());
	edit().completion.wait().await.unwrap();
	let mut bytes = answers.borrow_mut().pop().unwrap();
	bytes.fulfill(&Argument::Bytes(vec![9])).unwrap();
	first.completion.wait().await.unwrap();
	for _ in 0..2 {
		let kept = history.read_all(&Filter::default()).await.unwrap();
		let saved: Vec<_> = kept
			.iter()
			.filter(|kept| kept.record.coordinates().id.as_str() == Some("813"))
			.filter_map(|kept| match kept.record.body() {
				Body::Line { state, attachments, .. } => {
					Some((*state, attachments.iter().filter(|file| file.blob().is_some()).count()))
				}
				Body::Standing { .. } => None,
			})
			.collect();
		assert_eq!(saved, [(LineState::Edited, 1)]);
		edit().completion.wait().await.unwrap();
	}
	for mut answer in answers.borrow_mut().drain(..) {
		answer.break_with("the line dropped this file").unwrap();
	}
	let report = owner.close().await.unwrap();
	assert_eq!(report.refused, 0);
	assert_eq!(worker.await.unwrap(), report);
	client.session().release(&root).unwrap();
}

async fn aborted(runtime: Rc<Runtime>, client: &Client<HostPlatform>, path: &Path) {
	let answer = Rc::new(RefCell::new(None::<Resolver>));
	let pending = answer.clone();
	let source_host = client.session().host();
	let root = client
		.session()
		.spawn(move |_, _| {
			*pending.borrow_mut() = Some(source_host.defer_turn().map_err(|e| e.to_string())?);
			Ok(Argument::Void)
		})
		.unwrap();
	let (owner, worker) = SessionArchive::new(
		rooms_platform::HostPlatform,
		runtime,
		FileArchive::open(path.join("capture-aborted"), Options::default())
			.await
			.unwrap(),
	);
	let worker = tokio::task::spawn_local(worker.run());
	let recording = admit(&owner, 800, vec![file(client, &root, 1)]);
	while answer.borrow().is_none() {
		tokio::task::yield_now().await;
	}
	assert_eq!(owner.usage().captures, 1);
	worker.abort();
	assert!(worker.await.unwrap_err().is_cancelled());
	assert!(owner.close().await.is_err());
	assert!(recording.completion.wait().await.is_err());
	while owner.usage().captures != 0 {
		tokio::task::yield_now().await;
	}
	assert_eq!(owner.usage().requests, 0);
	assert_eq!(owner.usage().files, 0);
	answer
		.borrow_mut()
		.take()
		.unwrap()
		.break_with("capture owner retired")
		.unwrap();
	assert!(client.session().is_open());
	client.session().release(&root).unwrap();
}

struct Fixture(Vec<u8>);
impl rooms_glowcap::client::sources::Reader for Fixture {
	fn read(
		&self,
		offset: usize,
		length: usize,
	) -> std::pin::Pin<Box<dyn std::future::Future<Output = Result<Vec<u8>, String>>>> {
		let span = self.0[offset..offset + length].to_vec();
		Box::pin(async move { Ok(span) })
	}
}

async fn scoped_sources(client: &Client<HostPlatform>) {
	use rooms_glowcap::client::sources::{Source as Backing, Sources};
	let held = Rc::new(RefCell::new(Vec::<Ref>::new()));
	let received = held.clone();
	let receiver = client
		.session()
		.spawn(move |verb, args| {
			let verb = verb.ok_or("fixture requires a method")?;
			if verb != "putFiles" {
				return Err("fixture method".into());
			}
			let Some(Argument::Reference(blob)) = args.get(5) else {
				return Err("fixture source".into());
			};
			received.borrow_mut().push(blob.clone());
			Ok(Argument::Integer(1))
		})
		.unwrap();
	let archive = Archive::new(client.clone(), receiver.clone());
	let pool = Sources::new(HostPlatform);
	let description = FileDescription::new("file".into(), "text/plain".into(), 2, 0, 0).unwrap();
	let row = record("scoped", &description);
	archive
		.put_sources(
			&pool,
			&row,
			vec![Backing::reader(description.clone(), Fixture(vec![7, 8]))],
		)
		.await
		.unwrap();
	let scoped = held.borrow()[0].clone();
	assert!(
		client
			.session()
			.send(&scoped, "read", &[0.into(), 1.into()])
			.await
			.is_err(),
		"archive acknowledgement ends temporary source authority"
	);
	assert_eq!(pool.usage().bytes, 0);
	pool.send(
		client,
		&receiver,
		"putFiles",
		vec![rooms_glowcap::archive::record_row(&row)],
		vec![Backing::reader(description, Fixture(vec![7, 8]))],
	)
	.await
	.unwrap();
	let delivered = held.borrow()[1].clone();
	assert_eq!(
		client
			.session()
			.send(&delivered, "read", &[0.into(), 1.into()])
			.await
			.unwrap()
			.as_bytes(),
		Some([7].as_slice())
	);
	drop(pool);
	assert!(
		client
			.session()
			.send(&delivered, "read", &[0.into(), 1.into()])
			.await
			.is_err()
	);
	drop((archive, held, scoped, delivered));
	client.session().release(&receiver).unwrap();
}
async fn survives(runtime: Rc<Runtime>, client: &Client<HostPlatform>, target: Option<&Ref>, path: &Path) {
	let live = Rc::new(Cell::new(true));
	let active = live.clone();
	let reads = Rc::new(Cell::new(0));
	let count = reads.clone();
	let bytes: Rc<Vec<u8>> = Rc::new((0..CHUNK_BYTES + 3).map(|n| (n % 251) as u8).collect());
	let content = bytes.clone();
	let root = client
		.session()
		.spawn(move |verb, args| {
			let verb = verb.ok_or("fixture requires a method")?;
			let [Argument::Integer(offset), Argument::Integer(length)] = args else {
				return Err("source arguments".into());
			};
			if verb != "read" || !active.get() {
				return Err("source retired".into());
			}
			count.set(count.get() + 1);
			let span = content
				.get(*offset as usize..(*offset + *length) as usize)
				.ok_or("source range")?;
			Ok(Argument::Bytes(span.to_vec()))
		})
		.unwrap();
	let started = Rc::new(Notify::new());
	let release = Rc::new(Notify::new());
	let (owner, worker) = SessionArchive::new(
		rooms_platform::HostPlatform,
		runtime.clone(),
		Delayed {
			inner: FileArchive::open(
				path.join(if target.is_some() {
					"capture-peer"
				} else {
					"capture-local"
				}),
				Options::default(),
			)
			.await
			.unwrap(),
			started: started.clone(),
			release: release.clone(),
			first: true,
		},
	);
	let own = history(&owner, &runtime);
	let worker = tokio::task::spawn_local(worker.run());
	let blocked = admit(&owner, 500, Vec::new());
	started.notified().await;
	let id = if target.is_some() { 502 } else { 501 };
	let destination = target.map_or(Destination::Device, |held| Destination::Held(held.clone()));
	let recording = admit_to(
		&owner,
		destination,
		id,
		vec![file(client, &root, bytes.len()), file(client, &root, 1)],
	);
	while owner.usage().captures != 0 {
		tokio::task::yield_now().await;
	}
	assert_eq!(
		reads.get(),
		3,
		"all files must capture while the prior write is blocked"
	);
	assert_eq!(
		owner.usage().files,
		bytes.len() + 1,
		"completed capture stays charged until persistence"
	);
	live.set(false);
	drop(recording);
	release.notify_one();
	blocked.completion.wait().await.unwrap();
	// The dropped receipt gives no completion to wait on. The recording's bytes
	// stay charged until it is stored.
	while owner.usage().files != 0 {
		tokio::task::yield_now().await;
	}
	let filter = Filter {
		directory: Some("capture-directory".into()),
		..Default::default()
	};
	let expected = id.to_string();
	let archived = |rows: &[std::sync::Arc<rooms_application::archive::index::Entry>]| {
		rows.iter()
			.find(|row| row.record.coordinates().id.as_str() == Some(expected.as_str()))
			.map(|row| row.record.clone())
	};
	let local = own.read_all(&filter).await.unwrap();
	let destination = match target {
		None => own,
		Some(held) => {
			assert!(
				archived(&local).is_none(),
				"a held destination never lands on this device"
			);
			Archive::new(client.clone(), held.clone())
		}
	};
	let record = archived(&destination.read_all(&filter).await.unwrap()).unwrap();
	assert_eq!(
		destination
			.attachment(&record, 0)
			.await
			.unwrap()
			.read((CHUNK_BYTES - 2) as u64, 5)
			.await
			.unwrap(),
		bytes[CHUNK_BYTES - 2..]
	);
	assert_eq!(
		destination
			.attachment(&record, 1)
			.await
			.unwrap()
			.read(0, 1)
			.await
			.unwrap(),
		bytes[..1]
	);
	assert_eq!(reads.get(), 3, "storage must not return to retired sources");
	let report = owner.close().await.unwrap();
	assert_eq!(report.refused, 0);
	assert_eq!(report.lost_replies, 1);
	assert_eq!(worker.await.unwrap(), report);
	assert_eq!(owner.usage().files, 0);
	client.session().release(&root).unwrap();
}

async fn pressure(runtime: Rc<Runtime>, client: &Client<HostPlatform>, path: &Path, streams: bool) {
	let answers = Rc::new(RefCell::new(Vec::<Resolver>::new()));
	let pending = answers.clone();
	let source_host = client.session().host();
	let root = client
		.session()
		.spawn(move |_, _| {
			let reply = source_host.defer_turn().map_err(|e| e.to_string())?;
			pending.borrow_mut().push(reply);
			Ok(Argument::Void)
		})
		.unwrap();
	let (owner, worker) = SessionArchive::new(
		rooms_platform::HostPlatform,
		runtime,
		FileArchive::open(
			path.join(if streams {
				"capture-stream-pressure"
			} else {
				"capture-byte-pressure"
			}),
			Options::default(),
		)
		.await
		.unwrap(),
	);
	let (count, size, reason) = if streams {
		(MAX_STREAMS, 1, MetadataReason::PendingCaptures)
	} else {
		(
			4,
			rooms_application::files::MAX_FILE_BYTES,
			MetadataReason::PendingBytes,
		)
	};
	let mut recordings = Vec::new();
	for id in 0..count {
		recordings.push(admit(&owner, 601 + id as u64, vec![file(client, &root, size)]));
	}
	let metadata = admit(&owner, 700, vec![file(client, &root, size)]);
	assert_eq!(owner.usage().captures, count);
	assert_eq!(owner.usage().files, count * size);
	while answers.borrow().len() != count {
		tokio::task::yield_now().await;
	}
	let replies = core::mem::take(&mut *answers.borrow_mut());
	for mut reply in replies {
		reply.break_with("source capture refused").unwrap();
	}
	let worker = tokio::task::spawn_local(worker.run());
	// A source that refuses its bytes does not cost the line: it is kept the
	// way its room keeps it, with the file named and the refusal recorded.
	for recording in recordings {
		let FileRecording::MetadataOnly(MetadataReason::SourceFailed(refusal)) =
			recording.completion.wait().await.unwrap().files
		else {
			panic!("a refused source leaves a metadata-only line");
		};
		assert!(refusal.contains("source capture refused"), "{refusal}");
	}
	assert_eq!(
		metadata.completion.wait().await.unwrap().files,
		FileRecording::MetadataOnly(reason)
	);
	let report = owner.close().await.unwrap();
	assert_eq!(report.refused, 0);
	assert_eq!(report.metadata_only_recordings, count as u64 + 1);
	assert_eq!(worker.await.unwrap(), report);
	assert_eq!(owner.usage().captures, 0);
	assert_eq!(owner.usage().files, 0);
	client.session().release(&root).unwrap();
}
