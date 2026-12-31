mod capture_tests;
use super::{SessionArchive, tests};
use crate::archive::{
	Backend, Source,
	file::{FileArchive, Options},
	peer::{Config, Transport, run},
};
use glowcap::{ConnectOptions, PendingWork, Ref, Runtime, RuntimeConfig, tcp};
use rooms_application::{
	archive::{Attachment, Body, ConversationKind, Coordinates, Filter, LineState, Record},
	files::FileDescription,
};
use rooms_glowcap::client::{Client, archive::Archive, files::File};
use rooms_platform::HostPlatform;
use rooms_runtime::archive::session::{Destination, FileRecording, MAX_STREAMS, MetadataReason, Recording};
use std::{
	cell::{Cell, RefCell},
	rc::Rc,
	time::Duration,
};
use tokio::sync::oneshot;
struct Bytes {
	description: FileDescription,
	bytes: Vec<u8>,
}
impl Source for Bytes {
	fn description(&self) -> &FileDescription {
		&self.description
	}
	async fn read(&self, offset: u64, length: usize) -> Result<crate::archive::Chunk, rooms_runtime::Error> {
		Ok(self.bytes[offset as usize..offset as usize + length].to_vec().into())
	}
}
fn record(id: &str, description: &FileDescription) -> Record {
	Record::new(
		Coordinates {
			source: "source".into(),
			generation: "generation".into(),
			id: id.into(),
		},
		"directory".into(),
		Body::Line {
			conversation_kind: ConversationKind::Room,
			conversation: "garden".into(),
			from: "alice".into(),
			text: "file".into(),
			mine: false,
			at: 1,
			order: 1,
			state: LineState::Present,
			previews: Default::default(),
			links: Default::default(),
			attachments: vec![
				Attachment::new(
					description.name().into(),
					description.mime().into(),
					description.size() as u64,
					0,
					0,
					None,
				)
				.unwrap(),
			],
			filing: Default::default(),
		},
	)
	.unwrap()
}
/// This session's own history, read the way its content owner reads it.
fn history(owner: &SessionArchive, runtime: &Runtime) -> Archive<HostPlatform> {
	Archive::local(
		runtime.host().clone(),
		HostPlatform,
		owner.local_reader(runtime.host(), Filter::default()).unwrap(),
	)
}
fn record_message(owner: &SessionArchive, destination: Destination, id: u64, source: File<HostPlatform>) -> Recording {
	owner
		.record_message(
			destination,
			&"source".into(),
			&rooms_application::archive::recording::Message {
				generation: Some(&"generation".into()),
				kind: ConversationKind::Room,
				directory: &"directory".into(),
				conversation: &"garden".into(),
				nick: "bob",
				from: "alice",
				text: "file",
				previews: &Default::default(),
				links: &Default::default(),
				system: false,
				line: rooms_application::room::message::LineId::new(id),
				change: rooms_application::room::message::ChangeKind::Said,
				at: 1,
				filing: &Default::default(),
			},
			vec![source],
		)
		.unwrap()
		.unwrap()
}
#[tokio::test]
async fn session_archive_files_follow_their_named_destination() {
	rooms_testing::local_set::run_within(Duration::from_secs(20), scenario()).await;
}
async fn scenario() {
	let temp = rooms_testing::scratch::Scratch::create("session-archive-files");
	let peer_path = temp.join("peer");
	let description = FileDescription::new("file".into(), "text/plain".into(), 40_000, 0, 0).unwrap();
	let bytes: Vec<_> = (0..40_000).map(|n| (n % 251) as u8).collect();
	let mut seed = FileArchive::open(&peer_path, Options::default()).await.unwrap();
	seed.put_with_files(
		record("source", &description),
		&[Bytes {
			description: description.clone(),
			bytes: bytes.clone(),
		}],
	)
	.await
	.unwrap();
	drop(seed);
	let (stop, stopped) = oneshot::channel();
	let (ready, link) = oneshot::channel();
	let service = tokio::task::spawn_local(run(
		Config {
			memory: Default::default(),
			state: peer_path,
			transport: Transport::Tcp {
				profile: rooms_platform::serving::TcpProfile::Plain,
				bind: "127.0.0.1".into(),
				port: 0,
				announce: None,
			},
		},
		async {
			let _ = stopped.await;
		},
		|link| {
			ready.send(link.to_owned()).unwrap();
		},
		Rc::new(|_| {}),
	));
	let link = link.await.unwrap();
	let runtime = Rc::new(
		Runtime::open(RuntimeConfig::providers([tcp::provider(tcp::Config {
			profiles: tcp::Profiles::TCP,
			..Default::default()
		})]))
		.await
		.unwrap(),
	);
	let parsed = glowcap::parse_sturdyref(&link, glowcap::CaptpVersion::V1_0).unwrap();
	let session = runtime
		.connect(&parsed.locator, ConnectOptions::default())
		.await
		.unwrap();
	let reference = session.enliven(&link).await.unwrap();
	let client = Client::new(session, HostPlatform);
	let remote = Rc::new(Archive::new(client.clone(), reference.clone()));
	let source = remote.read_all(&Filter::default()).await.unwrap().remove(0);
	let blob = remote.attachment(&source.record, 0).await.unwrap();
	let source_file = || {
		File::new(
			client.clone(),
			rooms_application::room::attachment::Attachment {
				description: description.clone(),
				blob: blob.reference().clone(),
			},
		)
	};
	let (metadata, metadata_worker) =
		SessionArchive::new(rooms_platform::HostPlatform, runtime.clone(), tests::Memory::new());
	// A source read would fail: the declared file is larger than this blob.
	// Metadata-only recording must never invoke it.
	let large_source = || {
		File::new(
			client.clone(),
			rooms_application::room::attachment::Attachment {
				description: FileDescription::new(
					"large".into(),
					"text/plain".into(),
					rooms_application::files::MAX_FILE_BYTES as u64,
					0,
					0,
				)
				.unwrap(),
				blob: blob.reference().clone(),
			},
		)
	};
	let first: Vec<_> = (201..205)
		.map(|id| record_message(&metadata, Destination::Device, id, large_source()))
		.collect();
	assert_eq!(metadata.usage().files, 0);
	assert_eq!(metadata.usage().captures, 0);
	let second = record_message(&metadata, Destination::Device, 205, large_source());
	assert_eq!(metadata.usage().files, 0, "metadata-only work retains no source budget");
	let metadata_worker = tokio::task::spawn_local(metadata_worker.run());
	for recording in first {
		assert_eq!(
			recording.completion.wait().await.unwrap().files,
			FileRecording::MetadataOnly(MetadataReason::BackendUnsupported)
		);
	}
	assert_eq!(
		second.completion.wait().await.unwrap().files,
		FileRecording::MetadataOnly(MetadataReason::BackendUnsupported)
	);
	let records = history(&metadata, &runtime).read_all(&Filter::default()).await.unwrap();
	assert_eq!(records.len(), 6);
	for kept in records
		.iter()
		.filter(|kept| kept.record.kind() == rooms_application::archive::Kind::Line)
	{
		let Body::Line { attachments, .. } = kept.record.body() else {
			unreachable!()
		};
		assert_eq!(attachments[0].size(), rooms_application::files::MAX_FILE_BYTES);
		assert_eq!(attachments[0].blob(), None);
	}
	let metadata_report = metadata.close().await.unwrap();
	assert_eq!(metadata_report.metadata_only_recordings, 5);
	assert_eq!(metadata_report.refused, 0);
	assert_eq!(metadata_worker.await.unwrap(), metadata_report);
	let (owner, worker) = SessionArchive::new(
		rooms_platform::HostPlatform,
		runtime.clone(),
		FileArchive::open(temp.join("local"), Options::default()).await.unwrap(),
	);
	let worker = tokio::task::spawn_local(worker.run());
	assert_eq!(
		record_message(&owner, Destination::Device, 101, source_file())
			.completion
			.wait()
			.await
			.unwrap()
			.standing
			.unwrap(),
		Some(2)
	);
	let facade = history(&owner, &runtime);
	let local = facade.read_all(&Filter::default()).await.unwrap();
	assert_eq!(local.len(), 2);
	let scoped = facade
		.narrow(
			&Filter {
				conversation: Some("garden".into()),
				..Default::default()
			},
			rooms_application::archive::Access::Read,
		)
		.await
		.unwrap();
	let shared_blob = scoped.attachment(&local[0].record, 0).await.unwrap();
	assert_eq!(shared_blob.read(0, 1024).await.unwrap(), bytes[..1024]);
	assert!(
		scoped.put(&local[0].record).await.is_err(),
		"local history cannot acquire archive write authority"
	);
	let excluded = facade
		.narrow(
			&Filter {
				conversation: Some("other".into()),
				..Default::default()
			},
			rooms_application::archive::Access::Read,
		)
		.await
		.unwrap();
	assert!(
		excluded.attachment(&local[0].record, 0).await.is_err(),
		"attachment metadata cannot bypass scope"
	);
	// A recording sent to a held archive reaches only that archive, with its
	// bytes and its standing.
	assert_eq!(
		record_message(&owner, Destination::Held(reference.clone()), 102, source_file())
			.completion
			.wait()
			.await
			.unwrap()
			.standing
			.unwrap(),
		Some(3)
	);
	assert_eq!(facade.read_all(&Filter::default()).await.unwrap().len(), 2);
	let copied = remote
		.read_all(&Filter::default())
		.await
		.unwrap()
		.into_iter()
		.find(|kept| kept.record.coordinates().id.as_str() == Some("102"))
		.unwrap();
	let held_blob = remote.attachment(&copied.record, 0).await.unwrap();
	assert_eq!(held_blob.read(32_000, 8000).await.unwrap(), bytes[32_000..]);
	reads_pass_an_unfinished_store(&owner, &runtime, source_file(), &shared_blob, &bytes).await;
	owner.clear_source_when_ready(&"source".into()).await.unwrap();
	assert!(shared_blob.read(0, 1).await.is_err());
	assert!(facade.read_all(&Filter::default()).await.unwrap().is_empty());
	assert_eq!(
		held_blob.read(0, 1024).await.unwrap(),
		bytes[..1024],
		"erasing this session's own history leaves an archive held elsewhere alone"
	);
	let report = owner.close().await.unwrap();
	assert!(facade.read_all(&Filter::default()).await.is_err());
	assert_eq!(worker.await.unwrap(), report);
	// Closing this archive owner ended its readers without closing the same
	// transport retained by the source client, even while those readers survive.
	assert!(client.session().is_open());
	assert_eq!(remote.read_all(&Filter::default()).await.unwrap().len(), 3);
	assert_eq!(blob.read(0, 1024).await.unwrap(), bytes[..1024]);
	// A put whose source has not answered holds only its own record. The
	// revocation, the narrow, and the byte read queued behind it are all
	// answered while its bytes are still outstanding, in the order they came.
	let pending_source = Rc::new(std::cell::RefCell::new(None));
	let pending_reply = pending_source.clone();
	let source_started = Rc::new(tokio::sync::Notify::new());
	let started = source_started.clone();
	let source_host = client.session().host();
	let delayed = client
		.session()
		.spawn(move |_, _| {
			*pending_reply.borrow_mut() = Some(source_host.defer_turn().map_err(|e| e.to_string())?);
			started.notify_one();
			Ok(glowcap::Argument::Void)
		})
		.unwrap();
	let one_byte = FileDescription::new("one".into(), "text/plain".into(), 1, 0, 0).unwrap();
	let uploading = remote.clone();
	let upload = tokio::task::spawn_local(async move {
		uploading
			.put_files(
				&record("delayed-copy", &one_byte),
				&[rooms_application::room::attachment::Attachment {
					description: one_byte,
					blob: delayed,
				}],
			)
			.await
	});
	source_started.notified().await;
	let revoking = remote.clone();
	let revoke = tokio::task::spawn_local(async move { revoking.revoke_share("unknown").await });
	tokio::task::yield_now().await;
	drop(
		remote
			.narrow(&Filter::default(), rooms_application::archive::Access::Read)
			.await
			.unwrap(),
	);
	assert_eq!(
		blob.read(0, 1).await.unwrap(),
		bytes[..1],
		"a byte read was held behind an unfinished put"
	);
	assert!(
		!revoke.await.unwrap().unwrap(),
		"a revocation was held behind an unfinished put"
	);
	pending_source
		.borrow_mut()
		.take()
		.unwrap()
		.fulfill(&glowcap::Argument::Bytes(vec![9]))
		.unwrap();
	upload.await.unwrap().unwrap();
	assert_eq!(blob.read(0, 1).await.unwrap(), bytes[..1]);
	let (interrupted, task) = SessionArchive::new(
		rooms_platform::HostPlatform,
		runtime.clone(),
		FileArchive::open(temp.join("interrupted"), Options::default())
			.await
			.unwrap(),
	);
	let task = tokio::task::spawn_local(task.run());
	let held = history(&interrupted, &runtime);
	assert!(held.read_all(&Filter::default()).await.unwrap().is_empty());
	task.abort();
	assert!(task.await.unwrap_err().is_cancelled());
	assert!(
		interrupted.close().await.is_err(),
		"interrupted execution claimed a clean barrier"
	);
	assert!(held.read_all(&Filter::default()).await.is_err());
	assert!(client.session().is_open());
	drop(held);
	capture_tests::run(runtime.clone(), &client, &reference, &temp).await;
	drop(blob);
	drop(held_blob);
	drop(reference);
	drop(remote);
	client.session().close(PendingWork::Cancel).await.unwrap();
	runtime.close(PendingWork::Cancel).await.unwrap();
	stop.send(()).unwrap();
	service.await.unwrap().unwrap();
}

/// A store that has not finished holds only its own recording. A committed
/// file is still read while an archive elsewhere has yet to take the new one.
async fn reads_pass_an_unfinished_store(
	owner: &SessionArchive,
	runtime: &Runtime,
	source: File<HostPlatform>,
	committed: &rooms_glowcap::client::archive::Blob<HostPlatform>,
	bytes: &[u8],
) {
	let pending = Rc::new(RefCell::new(None::<glowcap::Resolver>));
	let deferred = pending.clone();
	let started = Rc::new(tokio::sync::Notify::new());
	let storing = started.clone();
	let host = runtime.host().clone();
	let stalled = runtime
		.host()
		.spawn(move |_, _| {
			*deferred.borrow_mut() = Some(host.defer_turn().map_err(|e| e.to_string())?);
			storing.notify_one();
			Ok(glowcap::Argument::Void)
		})
		.unwrap();
	let recording = record_message(owner, Destination::Held(stalled), 103, source);
	started.notified().await;
	let read = tokio::time::timeout(Duration::from_secs(2), committed.read(0, 1024))
		.await
		.expect("a committed file is read while another store is unfinished")
		.unwrap();
	assert_eq!(read, bytes[..1024]);
	pending
		.borrow_mut()
		.take()
		.unwrap()
		.break_with("the archive refused the file")
		.unwrap();
	assert!(recording.completion.wait().await.is_err());
}
