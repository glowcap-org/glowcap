//! The host table, with terminals and the transcripts that link them as the
//! objects it holds.
use super::*;
use crate::live::{
	Depth, Linked, Live, Sent,
	fixtures::{self, control, word},
	hosted::{
		self, Outgoing, Refused,
		tests::{change, follow, read, state},
	},
	kind::KINDS,
	terminal::{Change, Status},
	transcript::{self, Body, EntryId, Transcript},
};
use alloc::vec;

mod bounds;
mod named;
mod references;

/// Handles a test can compare: a process, an inbox, and an answer are
/// numbers, a link is its share, and a reference is what it reaches.
struct Plain;
impl Handles for Plain {
	type Process = u32;
	type Inbox = u32;
	type Attached = u32;
	type Answer = u32;
	type Link = ShareId;
	type Reference = Reach;
	type Name = u8;
}
type Table = Hosting<Plain>;
type Out = Effects<Plain>;

/// A place under the access `who`, and a process attached there.
fn attached(table: &mut Table, who: u32) -> ProcessId {
	let process = placed(table, who).unwrap();
	table.attach(process, |_| false, || 0).unwrap();
	process
}
/// The place of the access `who`, made when it has none.
fn placed(table: &mut Table, who: u32) -> Result<ProcessId, Refusal> {
	table.place(|held| *held == who, || Some(who)).map(|(id, _)| id)
}
fn open(table: &mut Table, process: ProcessId, under: Option<(ObjectId, Held)>) -> ObjectId {
	let mut out = Out::default();
	let id = table.open(process, "terminal", &state(), under, 0, &mut out).unwrap();
	assert!(out.is_empty());
	id
}
/// The number a linking transcript names another object by.
const LINK: Held = Held(7);
/// Open a transcript that links another object by `LINK`.
fn linking(table: &mut Table, process: ProcessId, under: Option<(ObjectId, Held)>, child_kind: &str) -> ObjectId {
	let mut state = Transcript::new(fixtures::head()).unwrap();
	let child = Body::Child(Linked {
		kind: word(child_kind),
		reference: LINK,
	});
	state.apply(fixtures::entry(0, "child", child)).unwrap();
	let state = hosted::state(&state).unwrap();
	let opened = table.open(process, "transcript", &state, under, 0, &mut Out::default());
	opened.unwrap()
}
fn share_of(table: &mut Table, process: ProcessId, object: ObjectId, words: &[&str]) -> Result<ShareId, Refusal> {
	let linked = table.share(
		process,
		object,
		follow(words).share,
		None,
		|reach| Ok::<_, ()>(reach.share),
		|_, _| {},
		&mut Out::default(),
	);
	linked.map(Result::unwrap)
}
/// What a share's link leads to.
fn link(share: ShareId, object: ObjectId) -> Reach {
	Reach::root(share, object)
}
/// What a terminal's one number leads to through a share.
fn number(table: &Table, share: ShareId, object: ObjectId) -> Reach {
	table.reference_at(share, object, Held(4))
}
/// What a linking transcript's link leads to through a share.
fn linked(table: &Table, share: ShareId, object: ObjectId) -> Reach {
	table.reference_at(share, object, LINK)
}
/// Follow with sends going to `inbox`, and hand back the object followed
/// and the first send, not yet delivered.
fn follows(table: &mut Table, reach: Reach, inbox: u32) -> Result<(FollowerId, ObjectId, Outgoing), Refusal> {
	let mut out = Out::default();
	let (id, kind) = table.follow(reach, Depth::Whole, |_| false, || inbox, &mut out)?;
	let (object, first) = out.sends.pop().unwrap();
	assert_eq!(table.kind(object), Some(kind));
	assert!(out.is_empty());
	Ok((id, object, first))
}
/// Follow, and deliver the first send so the reader holds what it shows.
fn following(table: &mut Table, reach: Reach, inbox: u32) -> Result<FollowerId, Refusal> {
	let (id, object, first) = follows(table, reach, inbox)?;
	let mut out = Out::default();
	assert_eq!(table.deliver(object, &first, Some, &mut out).len(), 1);
	assert!(out.is_empty());
	Ok(id)
}
/// A table, a process, a terminal it opened, and a share that operates it.
fn hosted() -> (Table, ProcessId, ObjectId, ShareId) {
	let mut table = Hosting::new(KINDS.to_vec());
	let process = attached(&mut table, 1);
	let object = open(&mut table, process, None);
	let operating = share_of(&mut table, process, object, &["operate"]).unwrap();
	(table, process, object, operating)
}
/// A table, a process, a linking transcript it opened, and a share of it
/// that operates the terminals under it.
fn nested() -> (Table, ProcessId, ObjectId, ShareId) {
	let mut table = Hosting::new(KINDS.to_vec());
	let process = attached(&mut table, 1);
	let parent = linking(&mut table, process, None, "terminal");
	let operating = share_of(&mut table, process, parent, &["operate"]).unwrap();
	(table, process, parent, operating)
}
fn apply(table: &mut Table, process: ProcessId, object: ObjectId, now: u64, what: &Change) -> Out {
	let mut out = Out::default();
	table.change(process, object, &change(what), now, &mut out).unwrap();
	out
}
fn write(table: &mut Table, process: ProcessId, object: ObjectId) -> Out {
	apply(table, process, object, 0, &Change::Write(b"ok\n".to_vec()))
}
fn end(table: &mut Table, process: ProcessId, object: ObjectId, now: u64) -> Out {
	apply(table, process, object, now, &Change::End(Status::Exited(0)))
}
/// Call the terminal's control with the outcome going to `answer`.
fn stop(table: &mut Table, share: ShareId, object: ObjectId, answer: u32) -> Result<CallId, Refusal> {
	let called = table.call(number(table, share, object), word("stop"), Vec::new(), answer, 0);
	called.map_err(|(why, back)| {
		assert_eq!(back, answer);
		why
	})
}
/// An inbox or an answer, and why it is told no.
type Told = (u32, Refusal);
/// What ended in a change: where the followers let go were sent, the links
/// withdrawn, and the answers refused.
fn ended(out: &Out) -> (&[Told], &[ShareId], &[Told]) {
	assert!(out.sends.is_empty());
	(&out.dropped, &out.withdrawn, &out.refused)
}
/// Who a change's sends go to.
fn receivers(out: &Out) -> Vec<(ObjectId, FollowerId)> {
	let each = |(object, send): &(ObjectId, Outgoing)| send.to.iter().map(|id| (*object, *id)).collect::<Vec<_>>();
	let mut to: Vec<_> = out.sends.iter().flat_map(each).collect();
	to.sort();
	to
}

#[test]
fn a_reader_follows_what_a_process_opened_as_its_share_shows_it() {
	let (mut table, process, object, operating) = hosted();
	let watching = share_of(&mut table, process, object, &[]).unwrap();
	let (operator, _, first) = follows(&mut table, link(operating, object), 1).unwrap();
	let (watcher, _, plain) = follows(&mut table, link(watching, object), 2).unwrap();
	assert_eq!(
		(first.held.as_slice(), plain.held.as_slice()),
		(&[Held(4)][..], &[][..])
	);
	assert_eq!(table.kind(object), Some("terminal"));
	assert_eq!(table.which(|who| *who == 1), Some((process, &1)));
	assert_eq!(table.opener(object), Some((process, &1)));
	let out = write(&mut table, process, object);
	assert_eq!(receivers(&out), [(object, operator), (object, watcher)]);

	let other = attached(&mut table, 2);
	let mut out = Out::default();
	let foreign = table.change(other, object, &change(&Change::Trim(1)), 0, &mut out);
	assert_eq!(foreign, Err(Refusal::Object));
	let unknown = table.open(process, "tape", &state(), None, 0, &mut out);
	assert_eq!(unknown, Err(Refusal::NoKind));
	let unread = table.open(process, "terminal", b"{}", None, 0, &mut out);
	assert_eq!(unread, Err(Refusal::Hosted(Refused::Value)));
	assert!(out.is_empty());
	// A reader leaves by where its sends go, and only through its own share.
	assert!(!table.unfollow(link(operating, object), |inbox| *inbox == 2));
	assert!(table.unfollow(link(watching, object), |inbox| *inbox == 2));
	assert!(!table.unfollow(link(watching, object), |inbox| *inbox == 2));
	assert_eq!(receivers(&write(&mut table, process, object)), [(object, operator)]);
}

#[test]
fn withdrawing_an_object_ends_what_is_under_it_and_what_came_through_it() {
	let (mut table, process, parent, share) = nested();
	let child = open(&mut table, process, Some((parent, LINK)));
	let lower = share_of(&mut table, process, child, &[]).unwrap();
	following(&mut table, link(share, parent), 1).unwrap();
	let through = linked(&table, share, parent);
	following(&mut table, through, 2).unwrap();
	stop(&mut table, share, child, 7).unwrap();
	let mut out = Out::default();
	table.withdraw(process, parent, &mut out).unwrap();
	assert_eq!(
		ended(&out),
		(
			&[(1, Refusal::Object), (2, Refusal::Object)][..],
			&[share, lower][..],
			&[(7, Refusal::Object)][..]
		)
	);
	assert_eq!(following(&mut table, link(share, parent), 3), Err(Refusal::Share));
	assert_eq!(table.child(parent, LINK), None);
	assert_eq!(table.withdraw(process, child, &mut out), Err(Refusal::Object));
}

#[test]
fn a_linked_object_is_reached_through_the_share_that_names_it_and_outlives_it() {
	let (mut table, process, parent, share) = nested();
	let target = open(&mut table, process, None);
	let other = attached(&mut table, 2);
	let theirs = open(&mut table, other, None);
	assert_eq!(table.link(process, parent, LINK, theirs), Err(Refusal::Object));
	assert_eq!(table.link(process, parent, LINK, parent), Err(Refusal::Object));
	table.link(process, parent, LINK, target).unwrap();
	assert_eq!(table.link(process, parent, LINK, target), Err(Refusal::Occupied));
	let under = table.open(
		process,
		"terminal",
		&state(),
		Some((parent, LINK)),
		0,
		&mut Out::default(),
	);
	assert_eq!(under, Err(Refusal::Occupied));
	assert_eq!(table.child(parent, LINK), Some(target));

	following(&mut table, link(share, parent), 1).unwrap();
	let through = linked(&table, share, parent);
	following(&mut table, through, 2).unwrap();
	stop(&mut table, share, target, 7).unwrap();
	// Withdrawing what names the link ends who came through its share, and
	// leaves the linked object hosted.
	let mut out = Out::default();
	table.withdraw(process, parent, &mut out).unwrap();
	assert_eq!(
		ended(&out),
		(
			&[(1, Refusal::Object), (2, Refusal::Object)][..],
			&[share][..],
			&[(7, Refusal::Object)][..]
		)
	);
	assert_eq!(table.kind(target), Some("terminal"));
	// Withdrawing the linked object ends the link with it.
	let parent = linking(&mut table, process, None, "terminal");
	table.link(process, parent, LINK, target).unwrap();
	table.withdraw(process, target, &mut out).unwrap();
	assert_eq!(table.child(parent, LINK), None);
}

#[test]
fn ending_a_share_lets_go_only_those_who_came_through_it() {
	let (mut table, process, object, operating) = hosted();
	let watching = share_of(&mut table, process, object, &[]).unwrap();
	following(&mut table, link(operating, object), 1).unwrap();
	let watcher = following(&mut table, link(watching, object), 2).unwrap();
	stop(&mut table, operating, object, 7).unwrap();
	let mut out = Out::default();
	table.unshare(process, operating, &mut out).unwrap();
	assert_eq!(
		ended(&out),
		(&[(1, Refusal::Share)][..], &[operating][..], &[(7, Refusal::Share)][..])
	);
	let mut out = write(&mut table, process, object);
	assert_eq!(receivers(&out), [(object, watcher)]);
	assert_eq!(table.unshare(process, operating, &mut out), Err(Refusal::Share));
}

#[test]
fn a_call_waits_for_its_process_to_take_it_and_settle_it() {
	let (mut table, process, object, share) = hosted();
	following(&mut table, link(share, object), 1).unwrap();
	let body = b"\"ls\\n\"".to_vec();
	let first = table
		.call(number(&table, share, object), word("write"), body.clone(), 1, 0)
		.unwrap();
	let second = stop(&mut table, share, object, 2).unwrap();
	let taken = Call {
		id: first,
		share,
		object,
		control: Held(4),
		verb: word("write"),
		body,
	};
	assert_eq!(table.calls(process, 1).unwrap(), [taken]);
	// An answer past a call's bound, or a refusal that is not one plain
	// line, leaves the call held.
	let long = vec![0; MAX_CALL_BYTES + 1];
	assert_eq!(table.settle(process, first, Ok(&long)), Err(Refusal::Size));
	assert_eq!(table.settle(process, first, Err("no\nnever")), Err(Refusal::Line));
	// Settling hands back where the answer goes, once.
	assert_eq!(table.settle(process, first, Ok(b"1")), Ok(1));
	assert_eq!(table.settle(process, first, Ok(b"1")), Err(Refusal::Call));
	assert_eq!(table.settle(process, second, Err("it had already stopped")), Ok(2));
	assert_eq!(table.calls(process, 8).unwrap(), []);

	let long = vec![b' '; MAX_CALL_BYTES + 1];
	let refused = table.call(number(&table, share, object), word("write"), long, 3, 0);
	assert_eq!(refused, Err((Refusal::Size, 3)));
	for _ in 0..MAX_CALLS {
		stop(&mut table, share, object, 4).unwrap();
	}
	assert_eq!(table.calls(process, 2).unwrap().len(), 2);
	assert_eq!(stop(&mut table, share, object, 5), Err(Refusal::Full));
}

#[test]
fn a_process_that_goes_away_leaves_its_objects_closed_as_lost() {
	let (mut table, process, object, share) = hosted();
	let follower = following(&mut table, link(share, object), 1).unwrap();
	stop(&mut table, share, object, 7).unwrap();
	stop(&mut table, share, object, 8).unwrap();
	table.calls(process, 1).unwrap();
	let mut out = Out::default();
	table.gone(process, 5, &mut out);
	let [(at, send)] = out.sends.as_slice() else {
		panic!("one send for the follower, not {}", out.sends.len());
	};
	assert_eq!((*at, send.to.as_slice()), (object, &[follower][..]));
	assert!(matches!(read(send), Sent::Step(step) if step.changes.contains(&Change::End(Status::Lost))));
	assert_eq!(out.refused, [(7, Refusal::Gone), (8, Refusal::Gone)]);
	assert!(out.dropped.is_empty() && out.withdrawn.is_empty());

	// A reader still follows the last state, and a control has no one to
	// answer it.
	assert!(following(&mut table, link(share, object), 2).is_ok());
	assert_eq!(stop(&mut table, share, object, 9), Err(Refusal::Gone));
	let late = table.change(process, object, &change(&Change::Trim(1)), 6, &mut out);
	assert_eq!(late, Err(Refusal::Process));
	assert_eq!(table.next_expiry(), Some(5 + KEEP_MS));
	assert_eq!(table.which(|who| *who == 1), None);

	// It is remembered while its object is kept, so revoking its access
	// still withdraws what it left.
	assert_eq!(table.opener(object), Some((process, &1)));
	let mut out = Out::default();
	table.found(process, Access::Ended, &mut out);
	assert_eq!(
		ended(&out),
		(&[(1, Refusal::Object), (2, Refusal::Object)][..], &[share][..], &[][..])
	);
	assert_eq!(table.kind(object), None);
}

#[test]
fn a_process_found_paused_has_its_calls_refused_and_keeps_what_it_opened() {
	let (mut table, process, object, share) = hosted();
	let follower = following(&mut table, link(share, object), 1).unwrap();
	stop(&mut table, share, object, 7).unwrap();
	assert_eq!(table.calls(process, 1).unwrap().len(), 1);
	stop(&mut table, share, object, 8).unwrap();
	let mut out = Out::default();
	table.found(process, Access::Paused, &mut out);
	assert_eq!(
		ended(&out),
		(&[][..], &[][..], &[(7, Refusal::Paused), (8, Refusal::Paused)][..])
	);
	assert_eq!(table.calls(process, 8), Ok(Vec::new()));
	// It is not gone: its follower is still owed what it writes once its
	// access resumes.
	assert_eq!(receivers(&write(&mut table, process, object)), [(object, follower)]);
	// One that has gone holds no calls, so there is nothing to refuse.
	let mut none = Out::default();
	table.found(ProcessId(99), Access::Paused, &mut none);
	assert!(none.is_empty());
}

#[test]
fn a_reader_is_admitted_as_its_process_access_was_found() {
	let (mut table, _, object, share) = hosted();
	following(&mut table, link(share, object), 1).unwrap();
	stop(&mut table, share, object, 7).unwrap();
	let mut out = Out::default();
	assert_eq!(table.admit(object, Access::Active, &mut out), Ok(()));
	assert!(out.is_empty());
	assert_eq!(table.admit(object, Access::Paused, &mut out), Err(Refusal::Paused));
	assert_eq!(ended(&out), (&[][..], &[][..], &[(7, Refusal::Paused)][..]));
	// An access that ended takes what its process opened, so the reader
	// that arrived finds nothing to follow.
	let mut out = Out::default();
	assert_eq!(table.admit(object, Access::Ended, &mut out), Ok(()));
	assert_eq!(ended(&out), (&[(1, Refusal::Object)][..], &[share][..], &[][..]));
	assert_eq!(follows(&mut table, link(share, object), 1).err(), Some(Refusal::Share));
	// Nothing opened what the table does not hold, so nothing is found.
	let mut none = Out::default();
	assert_eq!(table.admit(object, Access::Paused, &mut none), Ok(()));
	assert!(none.is_empty());
}

#[test]
fn revoking_a_process_withdraws_everything_it_opened() {
	let (mut table, process, object, share) = hosted();
	let other = attached(&mut table, 2);
	let theirs = open(&mut table, other, None);
	let kept = share_of(&mut table, other, theirs, &[]).unwrap();
	following(&mut table, link(share, object), 1).unwrap();
	stop(&mut table, share, object, 7).unwrap();
	let mut out = Out::default();
	table.found(process, Access::Ended, &mut out);
	assert_eq!(
		ended(&out),
		(&[(1, Refusal::Object)][..], &[share][..], &[(7, Refusal::Object)][..])
	);
	assert_eq!(table.kind(object), None);
	// Its place is given up, and the other keeps its own.
	assert_eq!(table.places().map(|(id, _)| id).collect::<Vec<_>>(), [other]);
	let reopened = table.open(process, "terminal", &state(), None, 0, &mut out);
	assert_eq!(reopened, Err(Refusal::Process));
	assert!(following(&mut table, link(kept, theirs), 2).is_ok());
}

#[test]
fn a_call_that_cannot_be_sent_to_its_process_is_refused_as_gone() {
	let (mut table, process, object, share) = hosted();
	following(&mut table, link(share, object), 1).unwrap();
	stop(&mut table, share, object, 7).unwrap();
	let taken = table.calls(process, 1).unwrap();
	let mut out = Out::default();
	table.unsent(process, taken[0].id, &mut out);
	assert_eq!(ended(&out), (&[][..], &[][..], &[(7, Refusal::Gone)][..]));
	// It is forgotten, so a second report finds nothing.
	let mut none = Out::default();
	table.unsent(process, taken[0].id, &mut none);
	table.unsent(ProcessId(99), taken[0].id, &mut none);
	assert!(none.is_empty());
}

#[test]
fn closing_the_session_withdraws_everything_and_detaches_every_process() {
	let (mut table, process, object, share) = hosted();
	let other = attached(&mut table, 2);
	let theirs = open(&mut table, other, None);
	let also = share_of(&mut table, other, theirs, &[]).unwrap();
	following(&mut table, link(share, object), 1).unwrap();
	stop(&mut table, share, object, 7).unwrap();
	let mut out = Out::default();
	table.close(&mut out);
	assert_eq!(
		ended(&out),
		(
			&[(1, Refusal::Object)][..],
			&[share, also][..],
			&[(7, Refusal::Closed)][..]
		)
	);
	assert_eq!((table.kind(object), table.kind(theirs)), (None, None));
	let reopened = table.open(process, "terminal", &state(), None, 0, &mut out);
	assert_eq!(reopened, Err(Refusal::Process));
	assert_eq!(table.which(|_| true), None);
}
