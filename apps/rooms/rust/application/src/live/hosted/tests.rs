//! A hosted object reached only through bytes, with a terminal as the kind.
use super::*;
use crate::live::{
	Depth, Detail, Follow, fixtures,
	kind::{KINDS, Kind},
	laws,
	terminal::{self, Change, Status, Terminal},
};
use alloc::vec;

pub(in crate::live) fn state() -> Vec<u8> {
	super::state(&fixtures::terminal(4)).unwrap()
}
fn kind(word: &str) -> Option<Kind> {
	KINDS.into_iter().find(|kind| kind.word() == word)
}
pub(in crate::live) fn follow(words: &[&str]) -> Follow {
	fixtures::follow(Detail::Full, words, Depth::Whole)
}
pub(in crate::live) fn change(change: &Change) -> Vec<u8> {
	super::change::<Terminal>(change).unwrap()
}
/// What a follower reads of one send.
pub(in crate::live) fn read(outgoing: &Outgoing) -> Sent<Terminal> {
	laws::read(&outgoing.bytes, &outgoing.held).unwrap().sent
}

#[test]
fn a_host_opens_each_kind_by_its_word_and_no_other() {
	assert_eq!(kind("terminal").unwrap().open(&state()).unwrap().kind(), "terminal");
	assert!(kind("transcript").is_some() && kind("tape").is_none());
	let refused = |state: &[u8]| kind("terminal").unwrap().open(state).err();
	assert_eq!(refused(b"{}"), Some(Refused::Value));
	assert_eq!(refused(&vec![b' '; Terminal::MAX_SENT_BYTES + 1]), Some(Refused::Value));
	// A state the kind reads and then refuses says why in the kind's words.
	let tall = core::str::from_utf8(&state())
		.unwrap()
		.replace("\"rows\":24", "\"rows\":2400");
	let line = alloc::format!("{}", terminal::Refusal::Size);
	assert_eq!(refused(tall.as_bytes()), Some(Refused::Kind(line)));
}

#[test]
fn a_change_reaches_each_follower_as_its_share_shows_it() {
	let mut object = kind("terminal").unwrap().open(&state()).unwrap();
	let (operator, first) = object.follow(follow(&["operate"])).unwrap();
	let (watcher, plain) = object.follow(follow(&[])).unwrap();
	assert_eq!(
		(first.held.as_slice(), plain.held.as_slice()),
		(&[Held(4)][..], &[][..])
	);
	assert!(matches!(read(&first), Sent::Snapshot(snapshot) if snapshot.revision == 0));

	let mut out = Sends::default();
	object
		.change(&change(&Change::Write(b"ok\n".to_vec())), &mut out)
		.unwrap();
	assert_eq!(object.revision(), 1);
	let mut to: Vec<_> = out.sends.iter().flat_map(|send| send.to.clone()).collect();
	to.sort();
	assert_eq!(to, [operator, watcher]);
	for send in &out.sends {
		assert!(matches!(read(send), Sent::Step(step) if step.revision == 1));
	}
	assert!(out.dropped.is_empty());
}

#[test]
fn a_refused_change_says_why_and_sends_nothing() {
	let mut object = kind("terminal").unwrap().open(&state()).unwrap();
	object.follow(follow(&[])).unwrap();
	let mut out = Sends::default();
	assert_eq!(object.change(b"{\"paint\":1}", &mut out), Err(Refused::Value));
	let running = change(&Change::End(Status::Running));
	let line = alloc::format!("{}", terminal::Refusal::Running);
	assert_eq!(object.change(&running, &mut out), Err(Refused::Kind(line)));
	assert_eq!((object.revision(), out), (0, Sends::default()));
}

#[test]
fn an_object_whose_producer_went_away_closes_once() {
	let mut object = kind("terminal").unwrap().open(&state()).unwrap();
	let (_, _) = object.follow(follow(&["operate"])).unwrap();
	let mut out = Sends::default();
	assert!(!object.closed());
	object.lose(&mut out).unwrap();
	assert!(object.closed());
	let [send] = out.sends.as_slice() else {
		panic!("{out:?}");
	};
	// The control went with the command, so the step names no reference.
	assert!(send.held.is_empty());
	assert!(matches!(read(send), Sent::Step(step) if step.changes.contains(&Change::End(Status::Lost))));
	object.lose(&mut out).unwrap();
	assert_eq!((object.revision(), out.sends.len()), (1, 1));
}

#[test]
fn a_follower_that_fell_behind_gets_one_snapshot_when_its_sends_settle() {
	let mut object = kind("terminal").unwrap().open(&state()).unwrap();
	let (id, _) = object.follow(follow(&[])).unwrap();
	let mut out = Sends::default();
	for _ in 0..8 {
		object.change(&change(&Change::Write(b"x".to_vec())), &mut out).unwrap();
	}
	let sent = out.sends.len();
	assert!(sent < 8);
	let mut late = Sends::default();
	for _ in 0..=sent {
		object.settled(id, &mut late);
	}
	let [snapshot] = late.sends.as_slice() else {
		panic!("{late:?}");
	};
	assert!(matches!(read(snapshot), Sent::Snapshot(snapshot) if snapshot.revision == 8));
	assert!(object.unfollow(id) && !object.unfollow(id) && object.followers() == 0);
}
