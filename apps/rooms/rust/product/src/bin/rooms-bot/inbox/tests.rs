use super::*;
use crate::bot::rooms::ConversationId;
use futures_util::FutureExt;
#[cfg(feature = "test-support")]
use std::{future::pending, time::Duration};

/// The names `inbox` holds, hidden ones included, or none before it is made.
pub(crate) fn names(inbox: &Path) -> Vec<String> {
	match std::fs::read_dir(inbox) {
		Ok(held) => held
			.map(|entry| entry.unwrap().file_name().into_string().unwrap())
			.collect(),
		Err(error) if error.kind() == std::io::ErrorKind::NotFound => Vec::new(),
		Err(error) => panic!("reading {}: {error}", inbox.display()),
	}
}

/// Poll `fetch` until its write has made its hidden sibling in `inbox`, so
/// the write waits between its steps.
#[cfg(feature = "test-support")]
pub(crate) async fn between(fetch: impl Future, inbox: &Path) {
	let made = async {
		while !names(inbox).iter().any(|name| name.starts_with('.')) {
			tokio::task::yield_now().await;
		}
	};
	tokio::select! {
		biased;
		_ = fetch => panic!("the fetch settled before its write began"),
		() = made => {}
	}
}

/// A fetch the session never answers ends with the share of the deadline
/// fetches may take, and the files after it are skipped without a fetch.
#[cfg(feature = "test-support")]
#[tokio::test(start_paused = true)]
async fn fetches_end_with_their_share_of_the_replys_deadline() {
	use crate::bot::{
		classify::Seq,
		rooms::{Attachment, Cursor, files::Files},
	};
	let scratch = rooms_testing::scratch::Scratch::create("bot-inbox-deadline");
	let (session, work) = (scratch.join("session"), scratch.join("work"));
	std::fs::create_dir_all(&session).unwrap();
	std::fs::create_dir_all(&work).unwrap();
	std::fs::write(session.join("fetch-faults"), "hang\n").unwrap();
	let store = Store::open(&scratch.join("bot")).unwrap();
	let file = |index| Attachment {
		token: "t".into(),
		index,
		name: format!("f{index}"),
		mime: "text/plain".into(),
		size: 1,
		width: 0,
		height: 0,
	};
	let trigger = Trigger {
		thread: Default::default(),
		opening_until: None,
		scope: None,
		seq: Seq(1),
		event: Cursor::start(),
		line: "l".into(),
		said: None,
		from: None,
		text: "x".into(),
		files: vec![file(0), file(1)],
	};
	let ends = fetch_ends(Instant::now() + std::time::Duration::from_secs(60));
	let fetched = tokio::time::timeout(
		std::time::Duration::from_secs(60),
		fetch(
			(&Files::open(&session), &store),
			&work,
			TurnId(1),
			&[trigger],
			ends,
			pending(),
		),
	)
	.await
	.expect("the fetches outlasted the reply's deadline");
	assert_eq!(
		fetched.unwrap(),
		[[
			Fetched::Skipped(OUT_OF_TIME.into()),
			Fetched::Skipped(OUT_OF_TIME.into())
		]]
	);
	assert!(Instant::now() >= ends);
	let calls = std::fs::read_to_string(session.join("calls.jsonl")).unwrap_or_default();
	assert_eq!(calls.matches("fetch").count(), 1, "{calls}");
}

/// A session with the files `t-0` to `t-2`, a turn's working directory,
/// and a line carrying one picture named `image.png` for each file.
#[cfg(feature = "test-support")]
fn pictures(label: &str) -> (rooms_testing::scratch::Scratch, Store, [Trigger; 3]) {
	use crate::bot::{
		classify::Seq,
		rooms::{Attachment, Cursor},
	};
	let scratch = rooms_testing::scratch::Scratch::create(label);
	let files = scratch.join("session").join("files");
	std::fs::create_dir_all(&files).unwrap();
	std::fs::create_dir_all(scratch.join("work")).unwrap();
	let store = Store::open(&scratch.join("bot")).unwrap();
	let trigger = |index| {
		std::fs::write(files.join(format!("t-{index}")), "x").unwrap();
		Trigger {
			thread: Default::default(),
			opening_until: None,
			scope: None,
			seq: Seq(u64::try_from(index).unwrap() + 1),
			event: Cursor::start(),
			line: "l".into(),
			said: None,
			from: None,
			text: String::new(),
			files: vec![Attachment {
				token: "t".into(),
				index,
				name: "image.png".into(),
				mime: "image/png".into(),
				size: 1,
				width: 0,
				height: 0,
			}],
		}
	};
	(scratch, store, [trigger(0), trigger(1), trigger(2)])
}

/// A saved file the harness removed leaves its index taken, so the next
/// file of the same name gets a name of its own.
#[cfg(feature = "test-support")]
#[tokio::test]
async fn a_later_file_numbers_after_the_highest_saved_index() {
	use crate::bot::rooms::files::Files;
	let (scratch, store, [first, second, third]) = pictures("bot-inbox-highest");
	let (rooms, work) = (Files::open(&scratch.join("session")), scratch.join("work"));
	let ends = Instant::now() + std::time::Duration::from_secs(30);
	let at = (&rooms, &store);
	let saved = fetch(at, &work, TurnId(1), &[first], ends, pending()).await;
	assert_eq!(saved.unwrap(), [[Fetched::Saved("inbox/1/1-image.png".into())]]);
	let saved = fetch_more(at, &work, TurnId(1), &[second], ends, pending()).await;
	assert_eq!(saved, [[Fetched::Saved("inbox/1/2-image.png".into())]]);
	std::fs::remove_file(work.join("inbox/1/1-image.png")).unwrap();
	let saved = fetch_more(at, &work, TurnId(1), &[third], ends, pending()).await;
	assert_eq!(saved, [[Fetched::Saved("inbox/1/3-image.png".into())]]);
}

/// A command of the turn that takes a line's number while the line's file
/// arrives keeps its file, and the line's goes after it.
#[cfg(feature = "test-support")]
#[tokio::test]
async fn a_file_whose_place_is_taken_while_it_arrives_goes_after_the_one_there() {
	use crate::bot::rooms::files::Files;
	let (scratch, store, [first, second, _]) = pictures("bot-inbox-taken");
	let gate = std::rc::Rc::new(tokio::sync::Notify::new());
	let (rooms, work) = (
		Files::gated(&scratch.join("session"), gate.clone()),
		scratch.join("work"),
	);
	let ends = Instant::now() + Duration::from_secs(30);
	let inbox = work.join("inbox/1");
	gate.notify_one();
	fetch((&rooms, &store), &work, TurnId(1), &[first], ends, pending()).await;
	let mut late = pin!(fetch_more(
		(&rooms, &store),
		&work,
		TurnId(1),
		std::slice::from_ref(&second),
		ends,
		pending()
	));
	between(late.as_mut(), &inbox).await;
	std::fs::write(inbox.join("2-image.png"), "taken").unwrap();
	gate.notify_one();
	let (saved, ()) = tokio::join!(late, async {
		while !names(&inbox).iter().any(|name| name.starts_with(".3-")) {
			tokio::task::yield_now().await;
		}
		gate.notify_one();
	});
	assert_eq!(saved, [[Fetched::Saved("inbox/1/3-image.png".into())]]);
	assert_eq!(std::fs::read(inbox.join("2-image.png")).unwrap(), b"taken");
}

/// A file the harness wrote in the turn's inbox counts toward no limit.
#[cfg(feature = "test-support")]
#[tokio::test]
async fn a_file_the_harness_left_takes_no_share_of_the_cap() {
	use crate::bot::rooms::files::Files;
	let (scratch, store, [first, second, _]) = pictures("bot-inbox-harness-file");
	let (rooms, work) = (Files::open(&scratch.join("session")), scratch.join("work"));
	let ends = Instant::now() + std::time::Duration::from_secs(30);
	let at = (&rooms, &store);
	fetch(at, &work, TurnId(1), &[first], ends, pending()).await;
	let big = std::fs::File::create(work.join("inbox/1/big.bin")).unwrap();
	big.set_len(TURN_CAP as u64).unwrap();
	let saved = fetch_more(at, &work, TurnId(1), &[second], ends, pending()).await;
	assert_eq!(saved, [[Fetched::Saved("inbox/1/2-image.png".into())]]);
}

/// A saved name at the highest index leaves no number for the next file,
/// which is refused for that.
#[cfg(feature = "test-support")]
#[tokio::test]
async fn a_file_after_the_highest_possible_index_is_refused() {
	use crate::bot::rooms::files::Files;
	let (scratch, store, [first, second, _]) = pictures("bot-inbox-last-index");
	let (rooms, work) = (Files::open(&scratch.join("session")), scratch.join("work"));
	let ends = Instant::now() + std::time::Duration::from_secs(30);
	let at = (&rooms, &store);
	fetch(at, &work, TurnId(1), &[first], ends, pending()).await;
	std::fs::write(work.join(format!("inbox/1/{}-last", usize::MAX)), "").unwrap();
	let saved = fetch_more(at, &work, TurnId(1), &[second], ends, pending()).await;
	let refused = "the turn's inbox holds a file at the highest index, which leaves no number for this one";
	assert_eq!(saved, [[Fetched::Skipped(refused.into())]]);
}

#[test]
fn each_attempt_gets_an_empty_inbox_and_a_planted_link_reaches_nothing() {
	let scratch = rooms_testing::scratch::Scratch::create("bot-inbox");
	let (work, elsewhere) = (scratch.join("work"), scratch.join("elsewhere"));
	std::fs::create_dir_all(&work).unwrap();
	std::fs::create_dir_all(&elsewhere).unwrap();
	std::fs::write(elsewhere.join("kept"), "outside").unwrap();
	fresh_inbox(&work, TurnId(1)).unwrap();
	std::fs::write(work.join("inbox/1/1-planted"), "left by the agent").unwrap();
	fresh_inbox(&work, TurnId(1)).unwrap();
	assert!(work.join("inbox/1").is_dir());
	assert!(!work.join("inbox/1/1-planted").exists(), "a later attempt starts empty");
	// A link in place of the turn's directory is removed as itself.
	std::os::unix::fs::symlink(&elsewhere, work.join("inbox/2")).unwrap();
	fresh_inbox(&work, TurnId(2)).unwrap();
	assert!(std::fs::symlink_metadata(work.join("inbox/2")).unwrap().is_dir());
	assert!(
		elsewhere.join("kept").exists(),
		"nothing the link pointed to is touched"
	);
	// A link in place of the shared directory is refused.
	std::fs::remove_dir_all(work.join("inbox")).unwrap();
	std::os::unix::fs::symlink(&elsewhere, work.join("inbox")).unwrap();
	assert!(fresh_inbox(&work, TurnId(3)).is_err());
	assert!(!elsewhere.join("3").exists());
}

#[test]
fn sweeping_and_removing_reach_only_an_inbox_of_its_own() {
	let scratch = rooms_testing::scratch::Scratch::create("bot-inbox-sweep");
	let store = Store::open(&scratch.join("bot")).unwrap();
	let (linked, kept) = (ConversationId::new("c1"), ConversationId::new("c2"));
	let elsewhere = scratch.join("elsewhere");
	std::fs::create_dir_all(elsewhere.join("5")).unwrap();
	let linked_work = store::work_dir(store.root(), linked.as_str());
	std::fs::create_dir_all(&linked_work).unwrap();
	std::os::unix::fs::symlink(&elsewhere, linked_work.join(DIRECTORY)).unwrap();
	let own = store::work_dir(store.root(), kept.as_str()).join(DIRECTORY);
	std::fs::create_dir_all(own.join("7")).unwrap();
	std::fs::create_dir_all(own.join("8")).unwrap();
	sweep(&store, &[TurnId(8)]);
	remove(&store, linked.as_str(), TurnId(5));
	assert!(
		elsewhere.join("5").is_dir(),
		"a linked inbox was swept or removed through"
	);
	assert!(
		!own.join("7").exists() && own.join("8").is_dir(),
		"an inbox of its own was not swept"
	);
	let log = std::fs::read_to_string(store.root().join("bot.log")).unwrap();
	assert_eq!(log.matches("is not a directory of its own").count(), 2, "{log}");
}

/// `trigger` with its file past the cap, which is skipped without a fetch,
/// so a fetch of it clears the inbox and does nothing more there.
#[cfg(feature = "test-support")]
fn skipped(mut trigger: Trigger) -> Trigger {
	trigger.files[0].size = FILE_CAP + 1;
	trigger
}

/// A clear asked for while a write is in flight waits for that write to
/// settle. The file lands before the clear, and the clear removes it.
#[cfg(feature = "test-support")]
#[tokio::test]
async fn a_clear_waits_for_the_write_in_flight_and_removes_what_it_saved() {
	use crate::bot::rooms::files::Files;
	let (scratch, store, [first, second, _]) = pictures("bot-inbox-clear-waits");
	let (session, work) = (scratch.join("session"), scratch.join("work"));
	let gate = std::rc::Rc::new(tokio::sync::Notify::new());
	let late_rooms = Files::gated(&session, gate.clone());
	let own_rooms = Files::open(&session);
	let ends = Instant::now() + Duration::from_secs(30);
	let inbox = work.join("inbox/1");
	let (first, skipped) = ([first], [skipped(second)]);
	let mut late = pin!(fetch_more(
		(&late_rooms, &store),
		&work,
		TurnId(1),
		&first,
		ends,
		pending()
	));
	between(late.as_mut(), &inbox).await;
	let mut clear = pin!(fetch((&own_rooms, &store), &work, TurnId(1), &skipped, ends, pending()));
	assert!(
		clear.as_mut().now_or_never().is_none(),
		"the clear did not wait for the write"
	);
	gate.notify_one();
	assert_eq!(late.await, [[Fetched::Saved("inbox/1/1-image.png".into())]]);
	assert_eq!(names(&inbox), ["1-image.png"]);
	let cleared = clear.await;
	let past = format!("it is larger than the {FILE_CAP} byte limit");
	assert_eq!(cleared.unwrap(), [[Fetched::Skipped(past)]]);
	assert_eq!(names(&inbox), Vec::<String>::new());
}

/// A fetch whose time runs out while its write waits between steps is told
/// as out of time, and its write leaves no sibling.
#[cfg(feature = "test-support")]
#[tokio::test(start_paused = true)]
async fn a_fetch_out_of_time_mid_write_leaves_no_sibling() {
	use crate::bot::rooms::files::Files;
	let (scratch, store, [first, ..]) = pictures("bot-inbox-out-of-time-mid-write");
	let (session, work) = (scratch.join("session"), scratch.join("work"));
	let rooms = Files::gated(&session, std::rc::Rc::new(tokio::sync::Notify::new()));
	let ends = Instant::now() + Duration::from_secs(1);
	let inbox = work.join("inbox/1");
	let first = [first];
	let mut fetching = pin!(fetch((&rooms, &store), &work, TurnId(1), &first, ends, pending()));
	between(fetching.as_mut(), &inbox).await;
	assert_eq!(fetching.await.unwrap(), [[Fetched::Skipped(OUT_OF_TIME.into())]]);
	assert_eq!(names(&inbox), Vec::<String>::new());
}

/// A clear whose stop comes while it waits for a write in flight clears and
/// saves nothing, and tells no outcome.
#[cfg(feature = "test-support")]
#[tokio::test]
async fn a_fetch_stopped_while_it_waits_to_clear_clears_nothing() {
	use crate::bot::rooms::files::Files;
	let (scratch, store, [first, second, _]) = pictures("bot-inbox-stopped-waiting");
	let (rooms, work) = (Files::open(&scratch.join("session")), scratch.join("work"));
	let ends = Instant::now() + Duration::from_secs(30);
	let first = [first];
	fetch((&rooms, &store), &work, TurnId(1), &first, ends, pending()).await;
	let lock = store.inbox(TurnId(1));
	let writing = lock.read().await;
	let stop = tokio::sync::Notify::new();
	let second = [second];
	let mut clear = pin!(fetch(
		(&rooms, &store),
		&work,
		TurnId(1),
		&second,
		ends,
		stop.notified()
	));
	assert!(clear.as_mut().now_or_never().is_none(), "the clear did not wait");
	stop.notify_one();
	let cleared = clear.now_or_never().expect("the stop did not end the wait");
	assert_eq!(cleared, None);
	drop(writing);
	assert_eq!(names(&work.join("inbox/1")), ["1-image.png"]);
}

/// The caller's stop, while a file is written, ends that write at its read
/// and leaves nothing, and the file after it is not started.
#[cfg(feature = "test-support")]
#[tokio::test]
async fn a_stop_mid_write_skips_the_files_after_it() {
	use crate::bot::rooms::files::Files;
	let (scratch, store, [first, second, _]) = pictures("bot-inbox-stopped-mid-write");
	let (session, work) = (scratch.join("session"), scratch.join("work"));
	let rooms = Files::gated(&session, std::rc::Rc::new(tokio::sync::Notify::new()));
	let ends = Instant::now() + Duration::from_secs(30);
	let inbox = work.join("inbox/1");
	let stop = tokio::sync::Notify::new();
	let both = [first, second];
	let mut fetching = pin!(fetch((&rooms, &store), &work, TurnId(1), &both, ends, stop.notified()));
	between(fetching.as_mut(), &inbox).await;
	stop.notify_one();
	let stopped = Fetched::Skipped(STOPPED.into());
	assert_eq!(fetching.await.unwrap(), [[stopped.clone()], [stopped]]);
	assert_eq!(names(&inbox), Vec::<String>::new());
}

/// A start removes from an open turn's inbox the sibling a cut write left,
/// and keeps the file saved beside it and the harness's own files, a hidden
/// one of a sibling's form included.
#[test]
fn a_start_removes_a_cut_writes_sibling_from_an_open_turn() {
	let scratch = rooms_testing::scratch::Scratch::create("bot-inbox-sweep-open");
	let store = Store::open(&scratch.join("bot")).unwrap();
	let own = store::work_dir(store.root(), "c1").join(DIRECTORY).join("4");
	std::fs::create_dir_all(&own).unwrap();
	std::fs::write(own.join("1-a.png"), "saved").unwrap();
	std::fs::write(own.join(".2-b.png.4242.part"), "cut").unwrap();
	std::fs::write(own.join(".notes"), "the harness's").unwrap();
	std::fs::write(own.join(".cache.7.part"), "the harness's").unwrap();
	sweep(&store, &[TurnId(4)]);
	let mut held = names(&own);
	held.sort();
	assert_eq!(held, [".cache.7.part", ".notes", "1-a.png"]);
}

/// A finished turn's removal waits for the write that holds its inbox, then
/// removes the directory without a failure to log.
#[tokio::test]
async fn a_removal_waits_for_the_write_in_flight() {
	let scratch = rooms_testing::scratch::Scratch::create("bot-inbox-removal-waits");
	let store = Store::open(&scratch.join("bot")).unwrap();
	let own = store::work_dir(store.root(), "c1").join(DIRECTORY).join("3");
	std::fs::create_dir_all(&own).unwrap();
	let lock = store.inbox(TurnId(3));
	let writing = lock.read().await;
	let mut removing = pin!(remove_after_writes(&store, "c1", TurnId(3)));
	assert!(removing.as_mut().now_or_never().is_none(), "the removal did not wait");
	std::fs::write(own.join("1-a.png"), "landed").unwrap();
	drop(writing);
	removing.await;
	assert!(!own.exists());
	let log = std::fs::read_to_string(store.root().join("bot.log")).unwrap_or_default();
	assert_eq!(log, "");
}

/// A clear whose time runs out while it waits for a write in flight clears
/// and saves nothing, and tells no outcome.
#[cfg(feature = "test-support")]
#[tokio::test(start_paused = true)]
async fn a_fetch_out_of_time_while_it_waits_to_clear_clears_nothing() {
	use crate::bot::rooms::files::Files;
	let (scratch, store, [first, second, _]) = pictures("bot-inbox-late-waiting");
	let (rooms, work) = (Files::open(&scratch.join("session")), scratch.join("work"));
	let first = [first];
	let later = Instant::now() + Duration::from_secs(30);
	fetch((&rooms, &store), &work, TurnId(1), &first, later, pending()).await;
	let lock = store.inbox(TurnId(1));
	let writing = lock.read().await;
	let second = [second];
	let ends = Instant::now() + Duration::from_secs(1);
	let cleared = fetch((&rooms, &store), &work, TurnId(1), &second, ends, pending()).await;
	assert_eq!(cleared, None);
	drop(writing);
	assert_eq!(names(&work.join("inbox/1")), ["1-image.png"]);
}

/// A conversation's agent working outside its managed directory reads that
/// conversation's inbox, one working in it reads its inbox in place, and a
/// session every conversation shares reads every conversation's inbox.
#[test]
fn a_turns_inbox_reach_follows_where_its_agent_works() {
	let root = Path::new("/w/bot");
	let managed = store::work_dir(root, "c1");
	assert_eq!(
		reach(root, false, Path::new("/repo"), &managed),
		Some(Reach::One(PathBuf::from("/w/bot/work/c1/inbox")))
	);
	assert_eq!(reach(root, false, &managed, &managed), None);
	let shared = reach(root, true, Path::new("/w/bot/agent-workspace"), &managed);
	assert_eq!(shared, Some(Reach::Every(PathBuf::from("/w/bot/work"))));
	assert_eq!(
		shared.map(|every| every.pattern()),
		Some(PathBuf::from("/w/bot/work/*/inbox"))
	);
	assert_eq!(path(&managed), Reach::One(path(&managed)).pattern());
}
