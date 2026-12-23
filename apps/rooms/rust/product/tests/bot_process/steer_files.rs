//! A line that would steer the working turn but carries files waits in a turn
//! of its own while they download, so the bot goes on admitting what it reads.
//! Once the files land while the run takes input, the line moves into the
//! working turn. When the run ends first, the line's own turn asks it.
use super::acp::parent;
use super::feed::{closed, hosted, hosting, lines, progress, transcripts};
use super::rig::{Bot, Rig, eventually, recorded_pid};
use super::thread_lines::acp;
use super::thread_session::threads;
use serde_json::{Value, json};
use std::{
	path::{Path, PathBuf},
	time::{Duration, Instant},
};

fn read(path: &Path) -> String {
	std::fs::read_to_string(path).unwrap_or_default()
}

/// A direct conversation `c1` whose turn works until `release`, with the next
/// fetches of a file answered as `faults` say (`fetch-faults` in the stand-in).
fn working(label: &str, faults: &[&str]) -> (Rig, Bot, PathBuf) {
	working_at(label, faults, None)
}

/// [`working`], with the bot armed at `fault`.
fn working_at(label: &str, faults: &[&str], fault: Option<&str>) -> (Rig, Bot, PathBuf) {
	let rig = hosting(label);
	let bot = rig.serve(acp(), fault);
	rig.direct(1, "c1", "wait-file:read it");
	let workdir = rig.workdir("c1");
	eventually("the turn to start", || {
		workdir.join("waiting.marker").exists().then_some(())
	});
	let faults: String = faults.iter().map(|fault| format!("{fault}\n")).collect();
	std::fs::write(rig.rooms.join("fetch-faults"), faults).unwrap();
	(rig, bot, workdir)
}

/// The asker of `c1` says `text` at `at` with one file.
fn sent(rig: &Rig, at: u64, text: &str) {
	std::fs::create_dir_all(rig.rooms.join("files")).unwrap();
	std::fs::write(rig.rooms.join("files").join("t-0"), "the file").unwrap();
	rig.push(json!({"at": at, "conversation": "c1", "kind": "direct", "text": text,
		"files": [{"token": "t", "index": 0, "name": "note.txt", "mime": "text/plain",
		"size": 8, "width": 0, "height": 0}]}));
}

/// [`sent`], and the file's fetch begins.
fn filed(rig: &Rig, at: u64, text: &str) {
	sent(rig, at, text);
	let faults = rig.rooms.join("fetch-faults");
	let left = read(&faults).lines().count() - 1;
	eventually("the fetch to begin", || {
		(read(&faults).lines().count() == left).then_some(())
	});
}

/// The rows of the ledger file whose triggers hold the line at `at`.
fn holding(rig: &Rig, at: u64) -> Vec<Value> {
	let event = format!("e{at:x}");
	let ledger = rig.ledger();
	ledger["turns"]
		.as_array()
		.unwrap()
		.iter()
		.filter(|row| {
			row["asked"]["triggers"]
				.as_array()
				.is_some_and(|triggers| triggers.iter().any(|trigger| trigger["event"] == event))
		})
		.cloned()
		.collect()
}

/// The turn the ledger file holds the line at `at` in, once it is a turn of
/// its own that has not started and the cursor's number has passed the line.
fn waiting_turn(rig: &Rig, at: u64) -> u64 {
	eventually("the line held in a waiting turn of its own", || {
		let rows = holding(rig, at);
		let [row] = rows.as_slice() else {
			return None;
		};
		let first = &row["asked"]["triggers"][0];
		let passed = rig.ledger()["cursor_seq"].as_u64()? > first["seq"].as_u64()?;
		let unstarted = row["progress"] == "ready" && row["spent"] == 0;
		(first["event"] == format!("e{at:x}") && passed && unstarted).then(|| row["id"].as_u64())?
	})
}

/// The first path under `inbox/` that `text` names.
fn saved_path(text: &str) -> String {
	text.split(|c: char| c.is_whitespace() || c == '"')
		.find(|word| word.starts_with("inbox/"))
		.unwrap_or_else(|| panic!("no saved path in {text}"))
		.trim_end_matches([',', '.', ')'])
		.to_owned()
}

/// While the files download, a request in another conversation is answered,
/// and the line still waits in its own turn until they land.
#[test]
fn a_request_elsewhere_starts_while_a_steering_lines_files_download() {
	let (rig, bot, workdir) = working("bot-steer-files-elsewhere", &["wait"]);
	filed(&rig, 2, "see this");
	rig.direct(3, "c2", "reply:two");
	eventually("the other conversation's reply", || {
		lines(&rig).iter().any(|line| line == "two").then_some(())
	});
	let waiting = waiting_turn(&rig, 2);
	assert!(!rig.rooms.join("fetch-go").exists());
	std::fs::write(rig.rooms.join("fetch-go"), "").unwrap();
	let steered = eventually("the line to steer the turn", || {
		Some(read(&workdir.join("steered.txt"))).filter(|text| !text.is_empty())
	});
	assert!(steered.contains("see this"), "{steered}");
	assert!(holding(&rig, 2).iter().all(|row| row["id"].as_u64() != Some(waiting)));
	std::fs::write(workdir.join("release"), "").unwrap();
	rig.wait_for_cursor(3);
	assert!(bot.stop().success());
}

/// While the files download, the file the ledger is loaded from holds the
/// line once, in a turn of its own, and the cursor has moved past it.
#[test]
fn a_line_whose_files_download_is_held_in_a_turn_of_its_own() {
	let (rig, bot, workdir) = working("bot-steer-files-held", &["hang"]);
	filed(&rig, 2, "see this");
	let waiting = waiting_turn(&rig, 2);
	let working = holding(&rig, 1)[0]["id"].as_u64();
	assert_ne!(
		Some(waiting),
		working,
		"the line joined the working turn before its files"
	);
	std::fs::write(workdir.join("release"), "").unwrap();
	rig.wait_for_cursor(2);
	assert!(bot.stop().success());
}

#[test]
fn files_that_land_while_the_run_works_move_the_line_into_it() {
	let (rig, bot, workdir) = working("bot-steer-files-land", &["wait"]);
	filed(&rig, 2, "see this");
	let waiting = waiting_turn(&rig, 2);
	std::fs::write(rig.rooms.join("fetch-go"), "").unwrap();
	let steered = eventually("the line to steer the turn", || {
		Some(read(&workdir.join("steered.txt"))).filter(|text| !text.is_empty())
	});
	assert_eq!(steered.lines().count(), 1, "{steered}");
	assert!(steered.contains("see this"), "{steered}");
	assert_eq!(read(&workdir.join(saved_path(&steered))), "the file");
	let rows = holding(&rig, 2);
	assert_eq!(rows.len(), 1, "{rows:?}");
	assert_eq!(
		rows[0]["id"],
		holding(&rig, 1)[0]["id"],
		"the working turn holds the line"
	);
	let ledger = rig.ledger();
	let turns = ledger["turns"].as_array().unwrap();
	assert!(
		turns.iter().all(|row| row["id"].as_u64() != Some(waiting)),
		"the waiting turn stayed: {turns:?}"
	);
	std::fs::write(workdir.join("release"), "").unwrap();
	rig.wait_for_cursor(2);
	assert!(bot.stop().success());
	assert_eq!(lines(&rig), ["read it"], "the moved line got a turn of its own");
	assert_eq!(read(&workdir.join("prompts.log")).lines().count(), 1);
	assert_eq!(
		rig.status()["status"]["turns_finished"],
		1,
		"the moved line's number counted as a finished turn"
	);
}

/// The run ends before the files land, so nothing moves: the line's own turn
/// fetches its files and asks it once. Its fetch and its run are held, so the
/// saved file is read before the turn is done and its inbox goes.
#[test]
fn a_line_whose_run_ends_before_its_files_land_takes_its_own_turn() {
	let (rig, bot, workdir) = working("bot-steer-files-ended", &["hang", "wait"]);
	filed(&rig, 2, "wait-file:see this");
	std::fs::write(workdir.join("release"), "").unwrap();
	eventually("the line's own fetch", || {
		rig.rooms.join("fetch-asked").exists().then_some(())
	});
	std::fs::remove_file(workdir.join("release")).unwrap();
	std::fs::write(rig.rooms.join("fetch-go"), "").unwrap();
	let prompts = workdir.join("prompts.log");
	eventually("the line's own run", || {
		(read(&prompts).lines().count() == 2).then_some(())
	});
	let asked = read(&workdir.join("prompt.txt"));
	assert!(asked.contains("see this"), "{asked}");
	assert_eq!(read(&workdir.join(saved_path(&asked))), "the file");
	std::fs::write(workdir.join("release"), "").unwrap();
	rig.wait_for_cursor(2);
	assert!(bot.stop().success());
	assert_eq!(lines(&rig), ["read it", "see this"]);
	assert!(read(&workdir.join("steered.txt")).is_empty());
	assert_eq!(read(&prompts).lines().count(), 2);
}

/// End the bot's adapter, whose agent waits in its resume, with no word of
/// why. The agent ends with it.
fn resume_dies(workdir: &Path) {
	use nix::{
		sys::signal::{Signal, kill},
		unistd::Pid,
	};
	let adapter = parent(recorded_pid(workdir, "harness.pid"));
	kill(Pid::from_raw(adapter), Signal::SIGKILL).unwrap();
}

/// The text of each message `prompt` lists as a line of JSON.
fn texts(prompt: &str) -> Vec<Value> {
	prompt
		.lines()
		.filter_map(|line| serde_json::from_str::<Value>(line).ok())
		.map(|line| line["text"].clone())
		.collect()
}

/// Two follow-ups, one with a file, join a turn whose agent is still resuming
/// its session, and the agent dies before it says anything. The run on a new
/// session is asked every line the turn holds, with the file where it was
/// saved, and its one reply answers them.
#[test]
fn follow_ups_to_a_resume_that_dies_silently_are_asked_on_the_new_session() {
	let rig = hosting("bot-steer-files-resume-dies");
	let bot = rig.serve(acp(), None);
	rig.direct(1, "c1", "reply:first");
	rig.wait_for_cursor(1);
	assert!(bot.stop().success());
	let workdir = rig.workdir("c1");
	std::fs::write(workdir.join("hold-resume"), "").unwrap();

	let bot = rig.serve(acp(), None);
	rig.direct(2, "c1", "look into it");
	eventually("the agent to wait in its resume", || {
		workdir.join("resume-held").exists().then_some(())
	});
	rig.direct(3, "c1", "and the tests");
	sent(&rig, 4, "wait-file:all of it");
	eventually("both follow-ups to join the turn", || {
		let rows = holding(&rig, 4);
		(rows.len() == 1 && rows == holding(&rig, 2) && rows == holding(&rig, 3)).then_some(())
	});
	resume_dies(&workdir);
	eventually("the run on a new session", || {
		workdir.join("waiting.marker").exists().then_some(())
	});
	let log = rig.log();
	assert!(log.contains("Trying once with a new session"), "{log}");
	let asked = read(&workdir.join("prompt.txt"));
	let (earlier, new) = asked.split_once("New messages for you:").unwrap();
	assert!(!earlier.contains("all of it"), "{asked}");
	assert_eq!(
		texts(new),
		["look into it", "and the tests", "wait-file:all of it"],
		"{asked}"
	);
	assert_eq!(read(&workdir.join(saved_path(new))), "the file");
	std::fs::write(workdir.join("release"), "").unwrap();
	rig.wait_for_cursor(4);
	assert!(bot.stop().success());
	assert_eq!(lines(&rig), ["first", "all of it"]);
	let steered = read(&workdir.join("steered.txt"));
	assert!(steered.is_empty(), "a line it was asked was also said to it: {steered}");
}

/// A message joins a turn that began with a command the agent offers, and the
/// agent dies in its resume before it says anything. The run on a new session
/// is asked both as messages, and its one reply answers them.
#[test]
fn a_command_a_follow_up_joined_is_asked_as_a_message_on_the_new_session() {
	let rig = hosting("bot-steer-command-resume-dies");
	rig.idle_ms.set(Some(300));
	let bot = rig.serve(acp(), None);
	rig.direct(1, "c1", "reply:one");
	rig.wait_for_cursor(1);
	let workdir = rig.workdir("c1");
	eventually("the agent to close after it offered its command", || {
		let offered = hosted(&rig, *threads(&rig).first()?)["commands"][0]["name"] == "review";
		(offered && !read(&workdir.join("closed.log")).is_empty()).then_some(())
	});
	std::fs::write(workdir.join("hold-resume"), "").unwrap();
	rig.direct(2, "c1", "/review the retry loop");
	eventually("the agent to wait in its resume", || {
		workdir.join("resume-held").exists().then_some(())
	});
	rig.direct(3, "c1", "reply:both");
	eventually("the follow-up to join the turn", || {
		let rows = holding(&rig, 3);
		(rows.len() == 1 && rows == holding(&rig, 2)).then_some(())
	});
	resume_dies(&workdir);
	rig.wait_for_cursor(3);
	assert!(bot.stop().success());
	let log = rig.log();
	assert!(log.contains("Trying once with a new session"), "{log}");
	let asked = read(&workdir.join("prompt.txt"));
	let (_, new) = asked.split_once("New messages for you:").expect(&asked);
	assert_eq!(texts(new), ["/review the retry loop", "reply:both"], "{asked}");
	assert_eq!(lines(&rig), ["one", "both"]);
}

/// What the asker says while the files download waits behind the line, and
/// stays there when the line moves into the working turn.
#[test]
fn a_second_line_read_during_the_download_is_heard_after_the_first() {
	let (rig, bot, workdir) = working("bot-steer-files-behind", &["wait"]);
	filed(&rig, 2, "see this");
	rig.direct(3, "c1", "and then this");
	eventually("the second line held behind the first", || {
		let rows = holding(&rig, 3);
		let row = rows.first()?;
		let passed = rig.ledger()["cursor_seq"].as_u64()? > row["asked"]["triggers"][1]["seq"].as_u64()?;
		let apart = row["id"] != holding(&rig, 1).first()?["id"];
		(rows.len() == 1 && rows == holding(&rig, 2) && apart && passed).then_some(())
	});
	std::fs::write(rig.rooms.join("fetch-go"), "").unwrap();
	let steered = eventually("the first line to steer the turn", || {
		Some(read(&workdir.join("steered.txt"))).filter(|text| !text.is_empty())
	});
	assert!(steered.contains("see this"), "{steered}");
	std::fs::write(workdir.join("release"), "").unwrap();
	eventually("the second line's own reply", || (lines(&rig).len() == 2).then_some(()));
	rig.wait_for_cursor(3);
	assert!(bot.stop().success());
	assert!(!read(&workdir.join("steered.txt")).contains("and then this"));
	let asked = read(&workdir.join("prompt.txt"));
	// The first line is listed for its file, and not asked again.
	let (earlier, new) = asked.split_once("New messages for you:").unwrap();
	assert!(earlier.contains("see this") && !new.contains("see this"), "{asked}");
	assert!(new.contains("and then this"), "{asked}");
}

/// The move's ledger write fails as a disk error does: the loop waits, and the
/// line keeps its waiting turn, which asks it once the working turn is done.
#[test]
fn a_line_whose_move_is_not_written_takes_its_own_turn() {
	let (rig, bot, workdir) = working_at("bot-steer-files-unwritten", &["wait"], Some("steer-write"));
	filed(&rig, 2, "see this");
	let waiting = waiting_turn(&rig, 2);
	std::fs::write(rig.rooms.join("fetch-go"), "").unwrap();
	eventually("the loop to wait after the failed move", || {
		rig.log().contains("os error 5").then_some(())
	});
	let ids: Vec<_> = holding(&rig, 2).iter().map(|row| row["id"].as_u64()).collect();
	assert_eq!(ids, [Some(waiting)], "the line left its waiting turn");
	std::fs::write(workdir.join("release"), "").unwrap();
	let prompts = workdir.join("prompts.log");
	eventually("the line's own run", || {
		(read(&prompts).lines().count() == 2).then_some(())
	});
	rig.wait_for_cursor(2);
	assert!(bot.stop().success());
	assert!(read(&workdir.join("steered.txt")).is_empty());
	let asked = read(&workdir.join("prompt.txt"));
	assert!(asked.contains("see this"), "{asked}");
	assert_eq!(lines(&rig).len(), 2);
}

/// The move's ledger write is refused, which waiting does not clear, so the
/// bot stops serving with the failure.
#[test]
fn a_move_whose_write_is_refused_ends_serving() {
	let (rig, mut bot, workdir) = working_at("bot-steer-files-refused", &["wait"], Some("steer-refused"));
	filed(&rig, 2, "see this");
	waiting_turn(&rig, 2);
	std::fs::write(rig.rooms.join("fetch-go"), "").unwrap();
	assert!(!bot.process.wait().success(), "the bot served on");
	assert!(rig.output().contains("os error 13"), "{}", rig.output());
	assert!(read(&workdir.join("steered.txt")).is_empty());
}

/// A bot stopped while a steering line's file waits between its write's
/// steps, with the working turn still running, ends that write at its read
/// before it exits: no sibling is left in the inbox.
#[test]
fn a_stop_while_a_steering_file_is_written_leaves_no_partial_file() {
	let (rig, bot, workdir) = working("bot-steer-files-stop-mid-write", &["between"]);
	filed(&rig, 2, "see this");
	let siblings = || -> Vec<PathBuf> {
		let Ok(turns) = std::fs::read_dir(workdir.join("inbox")) else {
			return Vec::new();
		};
		turns
			.flat_map(|turn| std::fs::read_dir(turn.unwrap().path()).unwrap())
			.map(|entry| entry.unwrap().path())
			.filter(|path| path.file_name().unwrap().to_string_lossy().starts_with('.'))
			.collect()
	};
	eventually("the write to wait between its steps", || {
		(!siblings().is_empty()).then_some(())
	});
	assert!(bot.stop().success());
	assert_eq!(siblings(), Vec::<PathBuf>::new());
}

/// A `fetch` command stalls while it holds the working turn's inbox, a
/// follow-up's file waits behind it, and a member stops the turn. The wait
/// ends at once and makes no inbox for the stopped turn, the follow-up is
/// answered in a turn of its own, and the bot's stop does not wait for the
/// command. This test holds the lock as that command's process does.
#[test]
fn a_stop_ends_a_files_wait_behind_a_stalled_command() {
	let (rig, bot, workdir) = working("bot-steer-files-stalled", &[]);
	let turn = holding(&rig, 1)[0]["id"].as_u64().unwrap().to_string();
	let inbox = workdir.join("inbox").join(&turn);
	assert!(!inbox.exists());
	let locks = rig.dir.join("inbox-locks");
	let stalled = std::fs::File::create(locks.join(&turn)).unwrap();
	stalled.try_lock().unwrap();
	sent(&rig, 2, "reply:the follow-up");
	waiting_turn(&rig, 2);
	let transcript = transcripts(&rig)[0];
	std::fs::write(rig.rooms.join("control-calls"), format!("{transcript} 1 stop\n")).unwrap();
	eventually("the stop to close the turn", || {
		(progress(&hosted(&rig, transcript)) == closed("stopped")).then_some(())
	});
	eventually("the follow-up's own reply", || {
		lines(&rig).iter().any(|line| line == "the follow-up").then_some(())
	});
	assert!(!inbox.exists(), "the stopped turn's inbox was made");
	assert!(read(&workdir.join("steered.txt")).is_empty());
	let stopping = Instant::now();
	assert!(bot.stop().success());
	assert!(
		stopping.elapsed() < Duration::from_secs(10),
		"the stop waited for the command"
	);
	drop(stalled);

	let bot = rig.serve(acp(), None);
	eventually("the start to remove the lock file", || {
		(std::fs::read_dir(&locks).unwrap().count() == 0).then_some(())
	});
	assert!(!inbox.exists());
	assert!(bot.stop().success());
}
