//! Operator Forget erases the exact room across retention changes and restart.
use super::*;
use crate::server::{
	document,
	tests::{config, start_config},
};
use rooms_application::{
	directory::creation::RecoveryKey,
	room::policy::RoomPolicy,
	server::{document::Document, history::file_name},
};
use rooms_glowcap::client::{
	Client,
	directory::Directory,
	room::{Messages, Room, SubscribeOptions},
};
use rooms_platform::HostPlatform;
use std::path::Path;

pub(super) struct Peer {
	pub(super) running: Running,
	pub(super) runtime: glowcap::Runtime,
	pub(super) session: Session,
	pub(super) client: Client<HostPlatform>,
	pub(super) directory: Directory<HostPlatform>,
}

impl Peer {
	pub(super) async fn start(path: &Path, history: bool) -> Self {
		let mut config = config(
			path.into(),
			tcp(),
			Asked::parse("operator").unwrap(),
			rooms_application::admission::Settings::defaults(8192, 1),
		);
		config.history = history;
		let running = start_config(config).await;
		let runtime = runtime().await;
		let dial = glowcap::parse_locator(&running.location).unwrap();
		let session = runtime.connect(&dial, ConnectOptions::default()).await.unwrap();
		let client = Client::new(session.borrowed(), HostPlatform);
		let directory = Directory::fetch(client.clone()).await.unwrap();
		Self {
			running,
			runtime,
			session,
			client,
			directory,
		}
	}

	pub(super) async fn seat(&self, room: glowcap::Ref) -> (Room<HostPlatform>, Messages) {
		let (room, mut messages) = Room::subscribe(self.client.clone(), room, "Ada", SubscribeOptions::default())
			.await
			.unwrap();
		// Give the inbox enough time to answer the arrival before posting.
		messages.next().await.unwrap().unwrap();
		(room, messages)
	}

	pub(super) async fn make(&self, name: &str, key: &RecoveryKey) -> (Room<HostPlatform>, Messages) {
		let opened = self.directory.open_managed(name, RoomPolicy::Open, key).await.unwrap();
		self.seat(opened.room).await
	}

	async fn forget(&self, name: &str) {
		let op = self.session.fetch(&self.running.capabilities[0].swiss).await.unwrap();
		assert!(matches!(
			self.session.send(&op, "forgetRoom", &[name.into()]).await.unwrap(),
			Argument::Void
		));
	}

	async fn forget_refused(&self, name: &str) -> String {
		let op = self.session.fetch(&self.running.capabilities[0].swiss).await.unwrap();
		refused(&self.session, &op, "forgetRoom", &[name.into()]).await
	}

	/// The factory reset: every authority row goes, kept lines stay.
	async fn reset(&self) {
		let op = self.session.fetch(&self.running.capabilities[0].swiss).await.unwrap();
		self.session
			.send(&op, "resetOperatorScope", &["all".into()])
			.await
			.unwrap();
	}

	pub(super) async fn stop(self) {
		self.session.close(PendingWork::Cancel).await.unwrap();
		self.running.stop.send(()).unwrap();
		self.running.task.await.unwrap().unwrap();
		self.runtime.close(PendingWork::Cancel).await.unwrap();
	}
}

pub(super) fn read_document(path: &Path) -> Document {
	Document::decode(&std::fs::read_to_string(path.join("rooms.json")).unwrap()).unwrap()
}

pub(super) fn room_history(root: &Path, key: &RecoveryKey) -> std::path::PathBuf {
	root.join("history").join(file_name(key.as_str()))
}

async fn seed(path: &Path, a: &RecoveryKey, b: &RecoveryKey) -> Peer {
	let peer = Peer::start(path, true).await;
	for (name, key, text) in [("Garden", a, "garden's kept line"), ("Shed", b, "shed's kept line")] {
		let (room, _messages) = peer.make(name, key).await;
		assert!(room.say(text).await.unwrap().is_some());
	}
	peer
}

async fn assert_restored(path: &Path, a: &RecoveryKey) {
	let peer = Peer::start(path, true).await;
	assert!(peer.directory.enter("Garden").await.is_err());
	let (garden, _garden_messages) = peer.make("Garden", a).await;
	assert!(garden.history().await.unwrap().is_empty());
	let (shed, _shed_messages) = peer.seat(peer.directory.enter("Shed").await.unwrap()).await;
	let kept = shed.history().await.unwrap();
	assert_eq!(kept.len(), 1);
	assert_eq!(kept[0].text, "shed's kept line");
	drop(shed);
	peer.stop().await;
}

/// A public room's name can read as the text of another's key.
#[tokio::test]
async fn forget_erases_only_the_room_its_row_names() {
	rooms_testing::local_set::run_within(Duration::from_secs(30), async {
		let root = Scratch::create("forget-public-name-alias");
		let peer = Peer::start(&root, true).await;
		let (keep, _keep_messages) = peer.seat(peer.directory.open("!garden").await.unwrap()).await;
		let (forget, _forget_messages) = peer.seat(peer.directory.open("#!garden").await.unwrap()).await;
		assert!(keep.say("A line in the other room").await.unwrap().is_some());
		assert!(forget.say("A line in the named room").await.unwrap().is_some());
		peer.forget("#!garden").await;
		assert!(peer.directory.enter("#!garden").await.is_err());
		assert_eq!(keep.history().await.unwrap()[0].text, "A line in the other room");
		let (reopened, _messages) = peer.seat(peer.directory.open("#!garden").await.unwrap()).await;
		assert!(reopened.history().await.unwrap().is_empty());
		peer.stop().await;
	})
	.await;
}

#[tokio::test]
async fn forget_erases_kept_lines_before_reply_with_history_on_or_off() {
	rooms_testing::local_set::run_within(Duration::from_secs(30), async {
		for keep in [true, false] {
			let root = Scratch::create("forget-history");
			let a = RecoveryKey::from_entropy([17; 16]);
			let b = RecoveryKey::from_entropy([18; 16]);
			let mut peer = seed(&root, &a, &b).await;
			if !keep {
				peer.stop().await;
				assert!(room_history(&root, &a).is_file());
				peer = Peer::start(&root, false).await;
			}
			peer.forget(a.as_str()).await;
			assert!(!room_history(&root, &a).exists(), "Forget finished the disk erase");
			assert!(read_document(&root).pending_history_delete.is_none());
			peer.stop().await;
			assert_restored(&root, &a).await;
		}
	})
	.await;
}

#[tokio::test]
async fn startup_finishes_a_committed_forget_before_or_after_unlink() {
	rooms_testing::local_set::run_within(Duration::from_secs(30), async {
		// After a factory reset only history names the room, so the commit
		// carries the authority unchanged, as the Forget turn does.
		for (already_unlinked, reset) in [(false, false), (true, false), (false, true), (true, true)] {
			let root = Scratch::create("replay-forget");
			let a = RecoveryKey::from_entropy([27; 16]);
			let b = RecoveryKey::from_entropy([28; 16]);
			let peer = seed(&root, &a, &b).await;
			if reset {
				peer.reset().await;
			}
			peer.stop().await;
			let mut state = document::open(Some(root.to_path_buf())).await.unwrap();
			let next = state.authority.with_room_forgotten(a.as_str()).unwrap();
			assert_eq!(next.is_none(), reset);
			let next = next.unwrap_or_else(|| state.authority.clone());
			state.install_forget(next, a.as_str().to_owned()).await.unwrap();
			drop(state);
			if already_unlinked {
				std::fs::remove_file(room_history(&root, &a)).unwrap();
			}
			assert_eq!(read_document(&root).pending_history_delete.as_deref(), Some(a.as_str()));

			let peer = Peer::start(&root, false).await;
			assert!(!room_history(&root, &a).exists());
			assert!(room_history(&root, &b).is_file());
			assert!(read_document(&root).pending_history_delete.is_none());
			peer.stop().await;
			if !reset {
				assert_restored(&root, &a).await;
			}
		}
	})
	.await;
}

#[tokio::test]
async fn forget_reaches_a_room_that_holds_only_a_subject() {
	rooms_testing::local_set::run_within(Duration::from_secs(60), async {
		let root = Scratch::create("forget-subject");
		let peer = Peer::start(&root, false).await;
		let (meadow, _messages) = peer.seat(peer.directory.open("Meadow").await.unwrap()).await;
		let subject = rooms_application::room::subject::Subject::new("left behind".into(), None).unwrap();
		meadow.set_subject(&subject).await.unwrap();
		drop(meadow);
		peer.stop().await;
		let kept = read_document(&root);
		assert_eq!(kept.subjects.as_slice().len(), 1);
		assert!(
			kept.linked_rooms.as_slice().is_empty(),
			"only the subject names the room"
		);

		// After a restart nobody is in the room.
		let peer = Peer::start(&root, false).await;
		peer.forget("Meadow").await;
		assert!(read_document(&root).subjects.as_slice().is_empty());
		peer.stop().await;
	})
	.await;
}

#[tokio::test]
async fn forget_reaches_rooms_only_history_holds_after_a_factory_reset() {
	rooms_testing::local_set::run_within(Duration::from_secs(60), async {
		// With history off, only the kept file still remembers the room.
		for keep in [true, false] {
			let root = Scratch::create("forget-after-reset");
			let key = RecoveryKey::from_entropy([47; 16]);
			let public = root.join("history").join(file_name("#garden"));
			let private = room_history(&root, &key);
			// A name whose file takes the long form.
			let wide = "\u{4e00}".repeat(rooms_application::server::rooms::MAX_ROOM);
			let long = root.join("history").join(file_name(&format!("#{wide}")));
			let peer = Peer::start(&root, true).await;
			let (garden, _garden_messages) = peer.seat(peer.directory.open("Garden").await.unwrap()).await;
			assert!(garden.say("garden's kept line").await.unwrap().is_some());
			let (shed, _shed_messages) = peer
				.seat(peer.directory.open_private("Shed", &key).await.unwrap())
				.await;
			assert!(shed.say("shed's kept line").await.unwrap().is_some());
			let (wide_room, _wide_messages) = peer.seat(peer.directory.open(&wide).await.unwrap()).await;
			assert!(wide_room.say("a long name's kept line").await.unwrap().is_some());
			drop((garden, shed, wide_room));
			peer.reset().await;
			peer.stop().await;
			assert!(
				public.is_file() && private.is_file() && long.is_file(),
				"a factory reset keeps history"
			);

			// After a restart no room is live and the authority names none.
			let peer = Peer::start(&root, keep).await;
			peer.forget("Garden").await;
			assert!(!public.exists(), "Forget erased the public room's kept lines");
			peer.forget(key.as_str()).await;
			assert!(!private.exists(), "Forget erased the private room's kept lines");
			peer.forget(&wide).await;
			assert!(!long.exists(), "Forget erased the long-named room's kept lines");
			assert!(read_document(&root).pending_history_delete.is_none());
			assert!(
				peer.forget_refused("Nowhere")
					.await
					.contains("This server owns no room named \"Nowhere\"")
			);
			assert!(
				peer.forget_refused("Garden")
					.await
					.contains("This server owns no room named \"Garden\""),
				"an erased file is forgotten once"
			);
			// Room names count UTF-16 units: 33 astral characters are 66.
			let astral = "\u{1F600}".repeat(rooms_application::server::document::MAX_DURABLE_ROOM);
			let refusal = peer.forget_refused(&astral).await;
			assert!(refusal.contains("room-too-long"), "{refusal}");
			peer.stop().await;
			// The private room's creator reopens it with none of its old lines.
			let peer = Peer::start(&root, true).await;
			let (shed, _shed_messages) = peer
				.seat(peer.directory.open_private("Shed", &key).await.unwrap())
				.await;
			assert!(shed.history().await.unwrap().is_empty());
			drop(shed);
			peer.stop().await;
		}
	})
	.await;
}

#[tokio::test]
async fn a_failed_unlink_leaves_the_committed_room_removal_for_startup() {
	rooms_testing::local_set::run_within(Duration::from_secs(30), async {
		let root = Scratch::create("interrupted-history-erase");
		let a = RecoveryKey::from_entropy([37; 16]);
		let b = RecoveryKey::from_entropy([38; 16]);
		seed(&root, &a, &b).await.stop().await;
		let history = room_history(&root, &a);
		let saved = root.join("garden.saved");
		std::fs::rename(&history, &saved).unwrap();
		std::fs::create_dir(&history).unwrap();

		let Peer {
			running,
			runtime,
			session,
			..
		} = Peer::start(&root, false).await;
		let op = session.fetch(&running.capabilities[0].swiss).await.unwrap();
		assert!(session.send(&op, "forgetRoom", &[a.as_str().into()]).await.is_err());
		assert!(running.task.await.unwrap().is_err());
		let _ = runtime.close(PendingWork::Cancel).await;
		assert_eq!(read_document(&root).pending_history_delete.as_deref(), Some(a.as_str()));

		std::fs::remove_dir(&history).unwrap();
		std::fs::rename(&saved, &history).unwrap();
		assert_restored(&root, &a).await;
		assert!(read_document(&root).pending_history_delete.is_none());
	})
	.await;
}

/// A public room's leftovers and a keyed room labeled with its name are two
/// rows, and each is forgotten alone.
#[tokio::test]
async fn forgetting_a_name_leaves_a_room_that_only_wears_it() {
	rooms_testing::local_set::run_within(Duration::from_secs(30), async {
		let root = Scratch::create("history-forget-label");
		let peer = Peer::start(&root, true).await;
		let (meadow, _messages) = peer.seat(peer.directory.open("Meadow").await.unwrap()).await;
		let subject = rooms_application::room::subject::Subject::new("left behind".into(), None).unwrap();
		meadow.set_subject(&subject).await.unwrap();
		drop(meadow);
		peer.stop().await;

		let peer = Peer::start(&root, true).await;
		let key = RecoveryKey::from_entropy([61; 16]);
		// A private room may share the name of a public one that waits.
		let opened = (peer.directory.open_managed("Meadow", RoomPolicy::Private, &key).await).unwrap();
		let (live, _messages) = peer.seat(opened.room).await;
		assert!(live.say("a live line").await.unwrap().is_some());
		peer.forget("Meadow").await;
		assert_eq!(live.history().await.unwrap().len(), 1, "the keyed room keeps its lines");
		assert!(room_history(&root, &key).exists());
		assert!(
			read_document(&root).subjects.as_slice().is_empty(),
			"the leftovers are gone"
		);
		peer.stop().await;
	})
	.await;
}

/// A row's act is for the room its version names, and not for another that has
/// taken the name since.
#[tokio::test]
async fn a_room_that_replaced_the_chosen_one_stays() {
	rooms_testing::local_set::run_within(Duration::from_secs(30), async {
		let root = Scratch::create("history-forget-replaced");
		let peer = Peer::start(&root, true).await;
		let op = peer.session.fetch(&peer.running.capabilities[0].swiss).await.unwrap();
		let row = async || {
			let (_, pages) = whole(&peer.session.send(&op, "operatorSnapshot", &[]).await.unwrap());
			let rows = &pages["stewardships"].1;
			let row = rows.iter().find(|row| text(row, 1) == "Orchard").unwrap();
			[Argument::from(text(row, 0)), text(row, 3).into()]
		};
		let (first, _messages) = peer.seat(peer.directory.open("Orchard").await.unwrap()).await;
		assert!(first.say("the first room").await.unwrap().is_some());
		let chosen = row().await;
		peer.forget("Orchard").await;
		let (second, _messages) = peer.seat(peer.directory.open("Orchard").await.unwrap()).await;
		assert!(second.say("the second room").await.unwrap().is_some());
		let why = refused(&peer.session, &op, "forgetRoom", &chosen).await;
		assert!(why.contains("changed after you chose it"), "{why}");
		assert_eq!(
			second.history().await.unwrap().len(),
			1,
			"the second room keeps its lines"
		);
		assert!(matches!(
			peer.session.send(&op, "forgetRoom", &row().await).await.unwrap(),
			Argument::Void
		));
		let why = refused(&peer.session, &op, "forgetRoom", &chosen).await;
		assert!(why.contains("no-such-room"), "a room already gone says so: {why}");
		peer.stop().await;
	})
	.await;
}

/// An act meant for an empty room is refused once somebody is in it.
#[tokio::test]
async fn a_room_chosen_while_empty_stays_once_somebody_joins() {
	rooms_testing::local_set::run_within(Duration::from_secs(30), async {
		let root = Scratch::create("history-forget-joined");
		let peer = Peer::start(&root, true).await;
		let key = RecoveryKey::from_entropy([62; 16]);
		let (live, _messages) = peer.make("Orchard", &key).await;
		let op = peer.session.fetch(&peer.running.capabilities[0].swiss).await.unwrap();
		let (_, pages) = whole(&peer.session.send(&op, "operatorSnapshot", &[]).await.unwrap());
		let entry = text(&pages["rooms"].1[0], 0).to_string();
		let steward = &pages["stewardships"].1[0];
		let orchard = [text(steward, 0), text(steward, 3)];
		let chosen = async |category: &str, rows: String| {
			let args = [category.into(), rows.as_str().into()];
			let answer = cells(&peer.session.send(&op, "operatorRetireChosen", &args).await.unwrap());
			(int(&answer, 0), int(&answer, 1), text(&answer, 2).to_string())
		};
		for (category, rows) in [
			(
				"stewardships",
				format!(r#"[["{}","{}","empty"]]"#, orchard[0], orchard[1]),
			),
			("rooms", format!(r#"[["{entry}","empty"]]"#)),
		] {
			let (retired, left, why) = chosen(category, rows).await;
			assert_eq!((retired, left), (0, 0), "{category}");
			assert!(why.contains("Someone joined"), "{category}: {why}");
			assert!(
				live.say("still here").await.unwrap().is_some(),
				"{category} left the room as it was"
			);
		}
		let empty = RecoveryKey::from_entropy([63; 16]);
		peer.directory
			.open_managed("Shed", RoomPolicy::Open, &empty)
			.await
			.unwrap();
		// A filter leaves the empty room alone in its list, counted by the directory.
		let only_empty = ["".into(), "stewardships:-occupied".into()];
		let (_, pages) = whole(&peer.session.send(&op, "operatorSnapshot", &only_empty).await.unwrap());
		let (_, rows, total) = &pages["stewardships"];
		assert_eq!((rows.len(), *total), (1, 1));
		let shed = [text(&rows[0], 0), text(&rows[0], 3)];
		assert_eq!(text(&rows[0], 1), "Shed");
		assert_eq!(pages["rooms"].2, 2, "each term is for its own list");
		// The room somebody is in stays, and the one after it goes. A room
		// already gone is counted, since that is what was asked for.
		let both = format!(
			r#"[["{}","{}","empty"],["{}","{}","empty"]]"#,
			orchard[0], orchard[1], shed[0], shed[1]
		);
		let (retired, left, why) = chosen("stewardships", both.clone()).await;
		assert_eq!((retired, left), (1, 0), "{why}");
		assert!(why.contains("Someone joined"), "{why}");
		assert_eq!(chosen("stewardships", both).await.0, 1);
		let refusal = refused(
			&peer.session,
			&op,
			"operatorSnapshot",
			&["".into(), "stewardships:-busy".into()],
		)
		.await;
		assert!(refusal.contains("filter is invalid"), "{refusal}");
		peer.stop().await;
	})
	.await;
}
