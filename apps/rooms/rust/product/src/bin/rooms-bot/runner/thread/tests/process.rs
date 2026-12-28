//! The process a thread holds, as the runner owns it: its group and that
//! group's record, the exit the reaper hears, a start that fails, and an end
//! that takes every process the harness left behind.
use super::*;
use crate::bot::{
	group,
	harness::{Act, Step},
	runner::{COULD_NOT_START, Spawned, spawn},
	store::Store,
};
use nix::{errno::Errno, sys::signal::kill, unistd::Pid};
use std::{path::Path, time::Instant as StdInstant};

/// The shell agent, which first starts a process that outlives it, holds its
/// output open, and writes its pid to `child.pid`.
fn leaving_a_child(prompt: &str) -> Invocation {
	let mut invocation = invocation(prompt);
	invocation.args = vec!["-c".into(), format!("sleep 300 & echo $! > child.pid; {AGENT}").into()];
	invocation
}

fn read_pid(path: &Path) -> i32 {
	std::fs::read_to_string(path).unwrap().trim().parse().unwrap()
}

/// Wait until the agent has written its child's pid to `path`.
async fn pid_written(path: &Path) {
	let until = StdInstant::now() + Duration::from_secs(20);
	while StdInstant::now() < until {
		if std::fs::read_to_string(path).is_ok_and(|text| text.trim().parse::<i32>().is_ok()) {
			return;
		}
		tokio::time::sleep(Duration::from_millis(20)).await;
	}
	panic!("the agent never wrote {}", path.display());
}

fn gone(pid: i32) -> bool {
	let until = StdInstant::now() + Duration::from_secs(5);
	while StdInstant::now() < until {
		if kill(Pid::from_raw(pid), None) == Err(Errno::ESRCH) {
			return true;
		}
		std::thread::sleep(Duration::from_millis(20));
	}
	false
}

/// A fresh bot inherits SIGCHLD ignored and blocked. Its own subscription must make
/// children waitable before spawn, even when Tokio can use pidfds itself.
#[tokio::test]
async fn observing_a_harness_exit_leaves_its_status_for_the_reaper() {
	const ISOLATED: &str = "GLOWCAP_TEST_IGNORED_SIGCHLD";
	let Some(observed) = std::env::var_os(ISOLATED) else {
		let scratch = Scratch::create("child-observer-proof");
		let observed = scratch.join("observed");
		let test = std::thread::current().name().unwrap().to_owned();
		let mut isolated = std::process::Command::new("python3");
		isolated
			.args([
				"-c",
				r#"import os, signal, sys
signal.signal(signal.SIGCHLD, signal.SIG_IGN)
signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGCHLD})
os.execv(sys.argv[1], sys.argv[1:])"#,
			])
			.arg(std::env::current_exe().unwrap())
			.args(["--exact", &test])
			.env(ISOLATED, &observed);
		let mut process = rooms_testing::child_process::Process::new(isolated.spawn().unwrap(), "ignored SIGCHLD")
			.within(Duration::from_secs(15));
		assert!(process.wait().success());
		assert!(observed.exists(), "the isolated process must run the ownership check");
		return;
	};

	#[cfg(target_os = "linux")]
	{
		let mut probe = std::process::Command::new("true").spawn().unwrap();
		assert_eq!(
			probe.wait().unwrap_err().raw_os_error(),
			Some(Errno::ECHILD as i32),
			"the inherited signal handler should auto-reap before the runner starts"
		);
	}

	let dirs = Dirs::new("bot-ignored-sigchld");
	let store = Store::open(&dirs.groups).unwrap();
	let groups = store.groups().unwrap();
	let place = Place {
		groups: &groups,
		..dirs.place()
	};
	let running = |script: &str| {
		let mut invocation = invocation("one");
		invocation.args = vec!["-c".into(), script.into()];
		invocation
	};
	let (_keep, mut shutdown) = watch::channel(false);
	let Ok(Ok(Spawned {
		mut watched,
		mut child_signal,
		..
	})) = spawn(
		running("while [ ! -f release ]; do sleep 0.1; done; exit 23"),
		&place,
		&shutdown,
		None,
	)
	else {
		panic!("the agent did not start");
	};
	let group = &mut watched.group;
	// A sibling's exit wakes our subscription while our own harness is still running.
	assert!(std::process::Command::new("true").status().unwrap().success());
	assert!(
		timeout(Duration::from_millis(50), group.exited(&mut child_signal))
			.await
			.is_err()
	);
	std::fs::write(dirs.work.join("release"), "").unwrap();
	timeout(Duration::from_secs(5), group.exited(&mut child_signal))
		.await
		.unwrap()
		.unwrap();
	timeout(Duration::from_secs(1), group.exited(&mut child_signal))
		.await
		.unwrap()
		.unwrap();
	group.stop(&mut watched.child, &mut child_signal).await.unwrap();
	assert_eq!(watched.child.wait().await.unwrap().code(), Some(23));
	assert_eq!(
		group.exited(&mut child_signal).await.unwrap_err().raw_os_error(),
		Some(Errno::ECHILD as i32)
	);
	assert!(group.stop(&mut watched.child, &mut child_signal).await.is_err());
	drop(watched);
	let record = groups.join(place.whose.record());
	let retained = std::fs::read(&record).unwrap();
	let Err(refused) = spawn(invocation("recovered"), &place, &shutdown, None) else {
		panic!("another harness started over an unconfirmed group");
	};
	assert!(refused.to_string().contains("restart the bot"), "{refused}");
	assert_eq!(std::fs::read(&record).unwrap(), retained);
	group::reap_all(&store).unwrap();
	let opened = open(invocation("recovered"), THREAD_IDLE, &place, &mut shutdown)
		.unwrap()
		.ok()
		.unwrap();
	let (ran, live) = hear(None, LONG, async |hearing| opened.first(hearing).await).await;
	assert!(answer(&ran).ends_with(" recovered"), "{:?}", ran.finish);
	assert!(ran.notes.is_empty(), "{:?}", ran.notes);
	live.unwrap().close().await;
	assert!(!record.exists());
	let Ok(Ok(Spawned {
		mut watched,
		mut child_signal,
		..
	})) = spawn(running("exit 0"), &place, &shutdown, None)
	else {
		panic!("the agent did not start");
	};
	timeout(Duration::from_secs(5), watched.group.exited(&mut child_signal))
		.await
		.unwrap()
		.unwrap();
	assert!(record.exists());
	drop(watched);
	assert!(
		!record.exists(),
		"abandoning an exited harness must reconcile its group"
	);
	std::fs::write(observed, "").unwrap();
}

/// The group is recorded beside the working directory, which holds only what
/// the agent makes, for as long as the process waits for its next turn.
#[tokio::test]
async fn the_group_is_recorded_outside_the_working_directory_while_the_process_lives() {
	let dirs = Dirs::new("bot-thread-record");
	let (_, live) = first(&dirs, "one").await;
	let record = std::fs::read_to_string(dirs.groups.join("c1")).unwrap_or_default();
	assert!(
		record.contains(r#""group":"#),
		"no record while the agent waits: {record:?}"
	);
	let listing: Vec<_> = std::fs::read_dir(&*dirs.work)
		.unwrap()
		.map(|entry| entry.unwrap().file_name())
		.collect();
	assert!(listing.is_empty(), "the working directory holds {listing:?}");
	live.unwrap().close().await;
	assert!(!dirs.recorded());
}

#[tokio::test]
async fn a_turn_past_its_deadline_ends_the_whole_group() {
	let dirs = Dirs::new("bot-thread-deadline-group");
	let place = dirs.place();
	let (_keep, mut shutdown) = watch::channel(false);
	let opened = open(leaving_a_child("wait"), THREAD_IDLE, &place, &mut shutdown)
		.unwrap()
		.ok()
		.unwrap();
	// The deadline is long enough for a loaded host's shell to write its pid.
	let (ran, live) = hear(None, Duration::from_secs(5), async |hearing| {
		opened.first(hearing).await
	})
	.await;
	assert_eq!(ran.finish, Finish::TimedOut);
	assert!(live.is_none());
	assert!(
		gone(read_pid(&dirs.work.join("child.pid"))),
		"the agent's child outlived the deadline"
	);
	assert!(!dirs.recorded(), "the group record outlived the process");
}

/// An agent that exits without an answer while a process it left behind
/// holds its output open fails the turn as the crash it is, with its
/// standard error's tail, and not at the deadline.
#[tokio::test]
async fn an_exit_without_an_answer_is_a_crash_while_a_process_it_left_behind_holds_the_output_open() {
	let dirs = Dirs::new("bot-thread-exit-held");
	let place = dirs.place();
	let (_keep, mut shutdown) = watch::channel(false);
	let opened = open(leaving_a_child("die"), THREAD_IDLE, &place, &mut shutdown)
		.unwrap()
		.ok()
		.unwrap();
	let started = StdInstant::now();
	let (ran, live) = hear(None, Duration::from_secs(60), async |hearing| {
		opened.first(hearing).await
	})
	.await;
	assert_eq!(ran.finish, Finish::Failed(FailureKind::Crash, "boom".into()));
	assert!(live.is_none());
	assert!(
		started.elapsed() < Duration::from_secs(30),
		"the turn waited for the deadline instead of the agent's exit"
	);
	assert!(
		gone(read_pid(&dirs.work.join("child.pid"))),
		"the process holding the output outlived the agent"
	);
}

/// A turn dropped while it runs lets its process go, and the process closes
/// with every process it left behind.
#[tokio::test]
async fn a_dropped_turn_closes_its_process_and_ends_its_group() {
	let dirs = Dirs::new("bot-thread-dropped");
	let place = dirs.place();
	let (_keep, mut shutdown) = watch::channel(false);
	let opened = open(leaving_a_child("wait"), THREAD_IDLE, &place, &mut shutdown)
		.unwrap()
		.ok()
		.unwrap();
	let child = dirs.work.join("child.pid");
	let abandoned = hear(None, LONG, async |hearing| {
		tokio::select! {
			_ = opened.first(hearing) => false,
			() = pid_written(&child) => true,
		}
	})
	.await;
	assert!(abandoned, "the turn ended on its own");
	// The process closes in the task that holds it, so the test waits without
	// blocking that task.
	let started = StdInstant::now();
	while dirs.recorded() {
		assert!(started.elapsed() < LONG, "the dropped turn's group record stayed");
		tokio::time::sleep(Duration::from_millis(20)).await;
	}
	assert!(gone(read_pid(&child)), "a dropped turn left its group running");
}

#[tokio::test]
async fn a_program_that_cannot_start_is_a_crash_not_an_error() {
	let dirs = Dirs::new("bot-thread-missing");
	let mut invocation = invocation("one");
	invocation.program = "/nonexistent/harness".into();
	let (_keep, mut shutdown) = watch::channel(false);
	let Ok(Err(ran)) = open(invocation, THREAD_IDLE, &dirs.place(), &mut shutdown) else {
		panic!("a missing program started or failed the bot");
	};
	assert_eq!(ran.heard, Heard::NeverRan);
	assert!(matches!(ran.finish, Finish::Failed(FailureKind::Crash, detail) if detail.contains(COULD_NOT_START)));
	assert!(!dirs.recorded());
}

#[tokio::test]
async fn every_step_the_agent_takes_reaches_the_sink_in_order_by_value() {
	let dirs = Dirs::new("bot-thread-sink");
	let place = dirs.place();
	let (_keep, mut shutdown) = watch::channel(false);
	let opened = open(invocation("steps"), THREAD_IDLE, &place, &mut shutdown)
		.unwrap()
		.ok()
		.unwrap();
	let mut seen = Vec::new();
	let mut sink = |step| seen.push(step);
	let hearing = Hearing {
		told: Told::new(mpsc::channel(1).1, None),
		deadline: Deadline::starting(LONG),
		shutdown: &mut shutdown,
		sink: &mut sink,
	};
	let (ran, live) = opened.first(hearing).await;
	assert!(answer(&ran).ends_with(" two"), "{:?}", ran.finish);
	assert_eq!(
		seen,
		[Step::of(Act::Prose("one".into())), Step::of(Act::Prose("two".into()))]
	);
	live.unwrap().close().await;
}
