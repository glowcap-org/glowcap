//! A turn shows its work in its agent line, against the file-backed session.
//! Every test reads the calls the stand-in logged, in order, and the
//! transcript it hosted, as a reader of the session would.
use super::rig::{Rig, cancels, eventually};
use serde_json::{Value, json};
use std::time::{Duration, Instant};

/// A rig whose session hosts transcripts.
pub(super) fn hosting(label: &str) -> Rig {
	hosts(Rig::new(label))
}

/// `rig`, with its session hosting transcripts.
pub(super) fn hosts(rig: Rig) -> Rig {
	std::fs::write(rig.rooms.join("hosting"), "").unwrap();
	rig
}

/// Every call the stand-in session logged.
pub(super) fn all_calls(rig: &Rig) -> Vec<Value> {
	let text = std::fs::read_to_string(rig.rooms.join("calls.jsonl")).unwrap_or_default();
	text.lines().map(|line| serde_json::from_str(line).unwrap()).collect()
}

/// The calls the stand-in session logged, but for those about the objects
/// the bot keeps beside every turn's transcript: the operator's reference and
/// the conversation's thread.
pub(super) fn calls(rig: &Rig) -> Vec<Value> {
	let all = all_calls(rig);
	let kept: Vec<Value> = all
		.iter()
		.filter(|call| call["call"] == "open" && matches!(call["text"].as_str(), Some("bot" | "thread")))
		.map(|call| call["base"].clone())
		.collect();
	let about = |call: &Value| {
		matches!(
			call["call"].as_str(),
			Some("open" | "share" | "link" | "change" | "withdraw")
		) && kept.contains(&call["base"])
	};
	all.into_iter().filter(|call| !about(call)).collect()
}

/// The calls that concern the transcript or the agent line, as names.
fn order(rig: &Rig) -> Vec<String> {
	calls(rig)
		.iter()
		.map(|call| call["call"].as_str().unwrap().to_owned())
		.filter(|call| matches!(call.as_str(), "host" | "change" | "withdraw" | "send" | "keep"))
		.collect()
}

/// The objects the session hosted as transcripts, in the order hosted.
pub(super) fn transcripts(rig: &Rig) -> Vec<u64> {
	let hosted = calls(rig).into_iter().filter(|call| {
		call["call"] == "host"
			&& call["text"]
				.as_str()
				.is_some_and(|text| text.starts_with("transcript "))
	});
	hosted.map(|call| call["base"].as_u64().unwrap()).collect()
}

/// The transcript the session holds as hosted object `n`.
pub(super) fn hosted(rig: &Rig, n: u64) -> Value {
	let bytes = std::fs::read(rig.rooms.join(format!("hosted-{n}.json"))).unwrap();
	serde_json::from_slice(&bytes).unwrap()
}

pub(super) fn progress(transcript: &Value) -> Value {
	transcript["head"]["progress"].clone()
}

pub(super) fn closed(ending: &str) -> Value {
	json!({ "closed": ending })
}

pub(super) fn entry_titles(transcript: &Value) -> Vec<String> {
	transcript["entries"]
		.as_array()
		.unwrap()
		.iter()
		.map(|entry| entry["title"].as_str().unwrap().to_owned())
		.collect()
}

/// The text each numbered line holds now, after its rewrites.
pub(super) fn lines(rig: &Rig) -> Vec<String> {
	let text = std::fs::read_to_string(rig.rooms.join("lines.jsonl")).unwrap_or_default();
	// A line's number is the stand-in's, which need not be its place.
	let mut held: Vec<(u64, String)> = Vec::new();
	for row in text.lines().map(|line| serde_json::from_str::<Value>(line).unwrap()) {
		let text = row["text"].as_str().unwrap().to_owned();
		match row["rewrote"].as_u64() {
			Some(number) => held.iter_mut().find(|(held, _)| *held == number).unwrap().1 = text,
			None => held.push((row["number"].as_u64().unwrap(), text)),
		}
	}
	held.into_iter().map(|(_, text)| text).collect()
}

pub(super) fn answered(rig: &Rig, text: &str) {
	rig.direct(1, "c1", text);
	rig.wait_for_cursor(1);
}

#[test]
fn a_turn_hosts_posts_its_link_feeds_its_steps_lands_the_answer_and_closes_done() {
	let rig = hosting("bot-feed-order");
	let bot = rig.serve(json!({}), None);
	answered(&rig, "steps:the answer");
	assert!(bot.stop().success(), "the bot exited with a failure");
	let order = order(&rig);
	assert_eq!(order[0], "host", "{order:?}");
	assert_eq!(order[1], "send", "the agent line follows the host: {order:?}");
	let first_change = order.iter().position(|call| call == "change").expect("no step was fed");
	let answer = order.iter().rposition(|call| call == "send").unwrap();
	assert!(
		first_change < answer,
		"a step reached the host before the answer: {order:?}"
	);
	assert_eq!(
		order.last().unwrap(),
		"change",
		"the record closes after the answer: {order:?}"
	);
	assert_eq!(rig.sent()[0]["text"], "", "the agent line opens with no text");
	assert_eq!(lines(&rig), ["the answer"]);
	let transcript = hosted(&rig, 1);
	assert_eq!(progress(&transcript), closed("done"));
	assert!(
		entry_titles(&transcript).contains(&"looking around".to_owned()),
		"{transcript}"
	);
}

#[test]
fn a_failed_turn_closes_failed_with_the_failure_line_as_a_notice() {
	let rig = hosting("bot-feed-failed");
	let bot = rig.serve(json!({}), None);
	answered(&rig, "fail:auth no");
	assert!(bot.stop().success());
	let line = lines(&rig).pop().unwrap();
	let transcript = hosted(&rig, 1);
	assert_eq!(progress(&transcript), closed("failed"));
	assert!(entry_titles(&transcript).contains(&line), "{line} not in {transcript}");
}

#[test]
fn a_retry_adds_a_notice_and_keeps_one_record() {
	let rig = hosting("bot-feed-retry");
	let bot = rig.serve(json!({}), None);
	answered(&rig, "crash-once");
	assert!(bot.stop().success());
	assert_eq!(calls(&rig).iter().filter(|call| call["call"] == "host").count(), 1);
	let transcript = hosted(&rig, 1);
	assert!(
		entry_titles(&transcript).contains(&"Trying again after the agent stopped unexpectedly.".to_owned()),
		"{transcript}"
	);
	assert_eq!(progress(&transcript), closed("done"));
}

#[test]
fn a_host_that_fails_leaves_an_ordinary_turn() {
	let rig = hosting("bot-feed-host-fails");
	std::fs::write(rig.rooms.join("host-faults"), "refused\n").unwrap();
	let bot = rig.serve(json!({}), None);
	answered(&rig, "steps:the answer");
	assert!(bot.stop().success());
	assert_eq!(rig.texts(), ["the answer"]);
	assert!(!order(&rig).contains(&"change".to_owned()));
	assert!(
		rig.log().contains("the turn shows no transcript, and goes on"),
		"{}",
		rig.log()
	);
}

#[test]
fn a_share_that_fails_withdraws_the_object_and_leaves_an_ordinary_turn() {
	let rig = hosting("bot-feed-share-fails");
	std::fs::write(rig.rooms.join("host-faults"), "share\n").unwrap();
	let bot = rig.serve(json!({}), None);
	answered(&rig, "steps:the answer");
	assert!(bot.stop().success());
	assert_eq!(order(&rig)[..2], ["host", "withdraw"]);
	assert_eq!(rig.texts(), ["the answer"]);
}

#[test]
fn a_change_that_fails_stops_the_feed_closes_it_lost_and_the_answer_still_lands() {
	let rig = hosting("bot-feed-change-fails");
	std::fs::write(rig.rooms.join("change-faults"), "unreachable\n").unwrap();
	let bot = rig.serve(json!({}), None);
	answered(&rig, "steps:the answer");
	assert!(bot.stop().success());
	assert_eq!(lines(&rig), ["the answer"]);
	assert_eq!(progress(&hosted(&rig, 1)), closed("lost"));
	let changes = calls(&rig).iter().filter(|call| call["call"] == "change").count();
	assert_eq!(changes, 2, "one failed change and the close as lost");
	assert_eq!(rig.log().matches("the transcript stops following the turn").count(), 1);
}

#[test]
fn a_change_that_stalls_never_delays_the_answer_past_the_hosting_deadline() {
	let rig = hosting("bot-feed-stall");
	std::fs::write(rig.rooms.join("change-faults"), "stall\n").unwrap();
	let bot = rig.serve(json!({}), None);
	let began = Instant::now();
	rig.direct(1, "c1", "steps:the answer");
	eventually("the answer", || (lines(&rig) == ["the answer"]).then_some(()));
	assert!(
		began.elapsed() < Duration::from_secs(5 + 4),
		"the answer waited {:?} for a stalled change",
		began.elapsed()
	);
	rig.wait_for_cursor(1);
	assert!(bot.stop().success());
	assert_eq!(progress(&hosted(&rig, 1)), closed("lost"));
}

#[test]
fn a_feed_that_stopped_with_a_step_pending_sends_only_the_close_as_lost() {
	let rig = hosting("bot-feed-stopped-pending");
	std::fs::write(rig.rooms.join("change-faults"), "stall\n").unwrap();
	let bot = rig.serve(json!({}), None);
	rig.direct(1, "c1", "steps-then-wait:the answer");
	let workdir = rig.workdir("c1");
	eventually("the agent to wait", || {
		workdir.join("waiting.marker").exists().then_some(())
	});
	// The first change is stalled in flight, so the step the agent takes now
	// stays pending in the record until the feed stops and closes.
	std::fs::write(workdir.join("release"), "").unwrap();
	rig.wait_for_cursor(1);
	assert!(bot.stop().success());
	assert_eq!(lines(&rig), ["the answer"]);
	let changes: Vec<Value> = calls(&rig)
		.into_iter()
		.filter(|call| call["call"] == "change")
		.collect();
	assert_eq!(
		changes.len(),
		2,
		"the stalled change and the close as lost, and nothing after it: {changes:?}"
	);
	assert!(
		changes[1]["text"].as_str().unwrap().contains("lost"),
		"the last change closes the record as lost: {changes:?}"
	);
}

#[test]
fn an_agent_line_the_ledger_cannot_write_withdraws_the_hosted_object_and_the_turn_goes_on() {
	let rig = hosting("bot-feed-line-write");
	let bot = rig.serve(json!({}), Some("agent-line-write"));
	answered(&rig, "steps:the answer");
	assert!(bot.stop().success());
	assert_eq!(order(&rig)[..2], ["host", "withdraw"], "{:?}", order(&rig));
	assert!(!rig.rooms.join("hosted-1.json").exists(), "the hosted object stays");
	assert_eq!(rig.texts(), ["the answer"]);
	assert!(
		rig.log().contains("the turn shows no transcript, and goes on"),
		"{}",
		rig.log()
	);
}

#[test]
fn a_restart_mid_turn_hosts_nothing_again_and_the_answer_still_rewrites_the_line() {
	let rig = hosting("bot-feed-restart");
	let mut bot = rig.serve(json!({}), None);
	rig.direct(1, "c1", "steps-then-wait:the answer");
	let workdir = rig.workdir("c1");
	eventually("the agent to wait", || {
		workdir.join("waiting.marker").exists().then_some(())
	});
	assert_eq!(order(&rig).iter().filter(|call| *call == "host").count(), 1);
	bot.kill();
	let bot = rig.serve(json!({}), None);
	std::fs::write(workdir.join("release"), "").unwrap();
	rig.wait_for_cursor(1);
	assert!(bot.stop().success());
	assert_eq!(
		order(&rig).iter().filter(|call| *call == "host").count(),
		1,
		"{:?}",
		order(&rig)
	);
	assert_eq!(lines(&rig), ["the answer"]);
}

#[test]
fn an_answer_of_no_reply_leaves_the_line_empty_and_the_record_closed_with_no_mark() {
	let rig = hosting("bot-feed-no-reply");
	let bot = rig.serve(json!({}), None);
	answered(&rig, "reply:[[no reply]]");
	assert!(bot.stop().success());
	assert_eq!(lines(&rig), [""]);
	let transcript = hosted(&rig, 1);
	assert_eq!(progress(&transcript), closed("done"));
	assert!(entry_titles(&transcript).contains(&"The agent chose not to reply.".to_owned()));
	assert!(
		!transcript.to_string().contains("[[no reply]]")
			|| entry_titles(&transcript).iter().all(|t| t != "[[no reply]]")
	);
}

#[test]
fn an_answer_that_ends_with_no_reply_posts_nothing_and_the_record_says_so() {
	let rig = hosting("bot-feed-no-reply-after");
	let bot = rig.serve(json!({}), None);
	answered(&rig, "reply:Nobody asked me. [[no reply]]");
	assert!(bot.stop().success());
	assert_eq!(lines(&rig), [""]);
	let transcript = hosted(&rig, 1);
	assert_eq!(progress(&transcript), closed("done"));
	let titles = entry_titles(&transcript);
	assert!(
		titles.contains(&"The agent chose not to reply.".to_owned()),
		"{titles:?}"
	);
}

/// What the session's stand-in logged of each call a reader made.
fn settled(rig: &Rig) -> Vec<String> {
	let settled = calls(rig).into_iter().filter(|call| call["call"] == "settle");
	settled.map(|call| call["text"].as_str().unwrap().to_owned()).collect()
}

#[test]
fn a_reader_who_stops_a_turn_cancels_its_prompt_and_the_record_closes_stopped_with_no_answer() {
	let rig = hosting("bot-feed-called-off");
	let bot = rig.serve(json!({}), None);
	rig.direct(1, "c1", "steps-then-wait:the answer");
	let workdir = rig.workdir("c1");
	eventually("the agent to wait", || {
		workdir.join("waiting.marker").exists().then_some(())
	});
	assert_eq!(
		hosted(&rig, 1)["head"]["stop"],
		json!({ "word": "operate", "reference": 1 })
	);
	let host = calls(&rig).into_iter().find(|call| call["call"] == "host").unwrap();
	assert!(
		host["text"].as_str().unwrap().ends_with("controls=Controls([])"),
		"the link a member follows holds no control: {host}"
	);
	// A call that is not the control's, a call of no hosted work, and then
	// the stop.
	std::fs::write(rig.rooms.join("control-calls"), "1 1 say\n7 1 stop\n1 1 stop\n").unwrap();
	rig.wait_for_cursor(1);
	assert_eq!(cancels(&workdir), 1, "the stop left the agent's prompt running");
	assert!(bot.stop().success());
	assert_eq!(
		settled(&rig),
		[
			"say refused: This work takes no such call.",
			"stop refused: The work already ended.",
			"stop done"
		]
	);
	assert_eq!(lines(&rig), [""], "a stopped turn says nothing");
	let transcript = hosted(&rig, 1);
	assert_eq!(progress(&transcript), closed("stopped"));
	assert_eq!(transcript["head"]["stop"], Value::Null);
	assert!(!workdir.join("release").exists());
}

/// A room's agent line is every reader's, so its link shows the work and
/// names no control.
#[test]
fn a_room_turn_shares_no_control() {
	let rig = hosting("bot-feed-room-no-control");
	let bot = rig.serve(json!({}), None);
	rig.room(1, "r1", "steps-then-wait:the answer", true);
	let workdir = rig.workdir("r1");
	eventually("the agent to wait", || {
		workdir.join("waiting.marker").exists().then_some(())
	});
	let host = calls(&rig).into_iter().find(|call| call["call"] == "host").unwrap();
	assert!(
		host["text"].as_str().unwrap().ends_with("controls=Controls([])"),
		"{host}"
	);
	std::fs::write(workdir.join("release"), "").unwrap();
	rig.wait_for_cursor(1);
	assert!(bot.stop().success());
	assert_eq!(lines(&rig), ["the answer"]);
}

/// Every transcript link the other member has been shown, in order.
pub(super) fn transcript_links(world: &super::captp::World) -> Vec<String> {
	let batch = super::session_rig::call(world.friend(), "tick", json!({"wait": ["0"]}));
	let shown = batch["pending"].as_array().unwrap().iter().filter_map(|event| {
		let links = event["event"]["notice"]["links"].as_array()?;
		let (kind, link) = (links.first()?.get(0)?, links.first()?.get(1)?);
		(kind == "transcript").then(|| link.as_str().unwrap().to_owned())
	});
	shown.collect()
}

/// The operator stops a working direct turn by the stop its reference shows,
/// while the asker follows the agent line's link, which holds no control. The
/// bot takes the call from its session, the turn ends with no answer, and the
/// asker reads the record closed as stopped.
#[test]
fn the_operator_stops_a_direct_turn_its_asker_reads_closed_stopped() {
	use super::captp::World;
	use super::captp_background::operated;
	use super::session_rig::{attach, host, run_within};
	use glowcap::PendingWork;
	use rooms_application::{
		live::{
			following::Wanted,
			transcript::{self, Ending, Progress, Transcript},
		},
		word::Word,
	};
	let world = World::new("bot-feed-live-stop");
	run_within(Duration::from_secs(90), async {
		let bot = world.serve();
		world.dm("steps-then-wait:the answer");
		let link = eventually("the agent line with its link", || transcript_links(&world).pop());
		let page = host().await;
		let view = attach(&page, &world.fixture.peers[1].link).await;
		let wanted = Wanted::new(transcript::KIND, &link, "brief").unwrap();
		let asker = view.live_following(&wanted).await.unwrap();
		let (operator, operating, selected) = operated(&view, &world).await;
		let turn = view.live_child(&operating, selected, true).await.unwrap();
		let (working, stamp) = loop {
			let Some(read) = turn.read().await.unwrap() else {
				continue;
			};
			let Some(copy) = read.copy else { continue };
			let shown = serde_json::from_slice::<Transcript>(&copy.state).unwrap();
			if shown.entries().iter().any(|entry| entry.title == "a draft") {
				break (shown, read.current.unwrap());
			}
		};
		let stop = working
			.head()
			.stop
			.clone()
			.expect("the operator's reference shows the stop");
		let verb = || Word::new(transcript::STOP).unwrap();
		let answer = turn.call(stamp, stop.reference, verb(), b"").await.unwrap();
		assert!(answer.is_empty(), "{answer:?}");
		let ended = loop {
			let Some(copy) = asker.read().await.unwrap().and_then(|read| read.copy) else {
				continue;
			};
			let shown = serde_json::from_slice::<Transcript>(&copy.state).unwrap();
			assert_eq!(shown.head().stop, None, "the asker's link holds no control");
			if shown.head().progress != Progress::Working {
				break shown;
			}
		};
		assert_eq!(ended.head().progress, Progress::Closed(Ending::Stopped));
		assert!(turn.call(stamp, stop.reference, verb(), b"").await.is_err());
		turn.release().await.unwrap();
		operator.release().await.unwrap();
		asker.release().await.unwrap();
		drop(view);
		page.close(PendingWork::Cancel).await.unwrap();
		world.stopped(bot);
		assert_eq!(world.count("direct", "the answer"), 0, "a stopped turn answered");
	});
	world.finish();
}

/// The second member follows the transcript the bot's line links while the
/// turn runs, reads its steps, then reads it closed, and the line holds the
/// answer.
#[test]
fn a_second_session_follows_the_link_while_the_turn_runs_and_reads_it_closed() {
	use super::captp::World;
	use super::session_rig::{attach, host, run_within};
	use glowcap::PendingWork;
	use rooms_application::live::{
		following::Wanted,
		transcript::{self, Progress, Transcript},
	};
	let world = World::new("bot-feed-live");
	run_within(Duration::from_secs(90), async {
		let bot = world.serve();
		world.dm("steps-then-wait:the answer");
		let link = eventually("the agent line with its link", || transcript_links(&world).pop());
		let page = host().await;
		let view = attach(&page, &world.fixture.peers[1].link).await;
		let wanted = Wanted::new(transcript::KIND, &link, "brief").unwrap();
		let hold = view.live_following(&wanted).await.unwrap();
		let read = async |until: &dyn Fn(&Transcript) -> bool| loop {
			let Some(read) = hold.read().await.unwrap() else {
				continue;
			};
			let shown = read
				.copy
				.map(|copy| serde_json::from_slice::<Transcript>(&copy.state).unwrap());
			if let Some(shown) = shown.filter(|shown| until(shown)) {
				break shown;
			}
			// A stopped follow never changes again, so waiting on would only
			// run out the test's deadline.
			if let Some(stopped) = read.stopped {
				panic!("the follow stopped {} before the copy arrived", stopped.word());
			}
		};
		let working = read(&|shown| shown.entries().iter().any(|entry| entry.title == "looking around")).await;
		assert_eq!(working.head().progress, Progress::Working);
		assert_eq!(
			world.count("direct", "the answer"),
			0,
			"the answer landed before the agent finished"
		);
		// The agent names its step before it marks that it waits, so the step
		// can reach this copy first.
		let waiting = eventually("the agent to wait", || {
			let work = std::fs::read_dir(world.rig.dir.join("work")).ok()?;
			let found = work.map(|found| found.unwrap().path());
			found.into_iter().find(|found| found.join("waiting.marker").exists())
		});
		std::fs::write(waiting.join("release"), "").unwrap();
		let ended = read(&|shown| shown.head().progress != Progress::Working).await;
		assert_eq!(ended.head().progress, Progress::Closed(transcript::Ending::Done));
		world.await_line("direct", "the answer");
		hold.release().await.unwrap();
		drop(view);
		page.close(PendingWork::Cancel).await.unwrap();
		world.stopped(bot);
	});
	world.finish();
}

/// A restarted session numbers its hosted objects from the start, so a turn
/// that outlived the restart holds the number the next turn's transcript now
/// has. Nothing that turn does reaches the other transcript.
#[test]
fn a_turn_that_outlived_a_session_restart_never_changes_the_next_turns_transcript() {
	use super::captp::{BOT, World};
	use super::session_rig::{attach, host, run_within};
	use glowcap::PendingWork;
	use rooms_application::live::{
		following::Wanted,
		transcript::{self, Progress, Transcript},
	};
	let mut world = World::new("bot-feed-restart");
	// The bot makes its work directory when its first turn starts, so before
	// then nothing waits.
	let waiting = |world: &World| -> Vec<std::path::PathBuf> {
		let work = std::fs::read_dir(world.rig.dir.join("work")).into_iter().flatten();
		let found = work.map(|found| found.unwrap().path());
		found.filter(|found| found.join("waiting.marker").exists()).collect()
	};
	run_within(Duration::from_secs(150), async {
		let bot = world.serve();
		world.room(&format!("@{BOT} steps-then-wait:from the room"));
		let first = eventually("the room's turn to wait", || {
			Some(waiting(&world)).filter(|found| found.len() == 1)
		});
		let room = eventually("the room turn's agent line with its link", || {
			transcript_links(&world).pop()
		});
		world.fixture.peers[0].restart();
		world.dm_again("steps-then-wait:from the direct");
		let link = eventually("the direct turn's agent line with its link", || {
			transcript_links(&world).into_iter().find(|link| *link != room)
		});
		let page = host().await;
		let view = attach(&page, &world.fixture.peers[1].link).await;
		let wanted = Wanted::new(transcript::KIND, &link, "brief").unwrap();
		// A new hold answers what the host holds as soon as it has reached it.
		let shown = async || {
			let hold = view.live_following(&wanted).await.unwrap();
			let copy = loop {
				if let Some(copy) = hold.read().await.unwrap().and_then(|read| read.copy) {
					break copy;
				}
			};
			hold.release().await.unwrap();
			serde_json::from_slice::<Transcript>(&copy.state).unwrap()
		};
		eventually("both turns to wait", || (waiting(&world).len() == 2).then_some(()));
		// The last step the direct turn takes before it waits has ended in
		// its transcript, so nothing of its own is still on the way.
		let before = loop {
			let before = shown().await;
			let ended = |entry: &transcript::Entry| entry.title == "looking around" && entry.ended.is_some();
			if before.entries().iter().any(ended) {
				break before;
			}
		};
		assert_eq!(before.head().progress, Progress::Working);
		std::fs::write(first[0].join("release"), "").unwrap();
		eventually("the room's turn to end", || {
			world.rig.log().contains("turn 0 finished").then_some(())
		});
		assert_eq!(
			shown().await,
			before,
			"the turn that outlived the restart changed the next turn's transcript"
		);
		for found in waiting(&world) {
			std::fs::write(found.join("release"), "").unwrap();
		}
		world.await_line("direct", "from the direct");
		// The close follows the answer, so the reader asks until it has it.
		let ended = loop {
			let ended = shown().await.head().progress;
			if ended != Progress::Working {
				break ended;
			}
		};
		assert_eq!(ended, Progress::Closed(transcript::Ending::Done));
		drop(view);
		page.close(PendingWork::Cancel).await.unwrap();
		world.stopped(bot);
	});
	world.finish();
}
