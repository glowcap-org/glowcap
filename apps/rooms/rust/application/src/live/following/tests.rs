//! The table of what a session follows, with terminals as the objects.
use super::*;
use crate::live::{
	Sent, Snapshot, Step, fixtures,
	kind::KINDS,
	terminal::{Change, Status, Terminal},
	wire::PAGE_BYTES,
};
use crate::room::links::Invalid as LineLinkInvalid;
use alloc::{rc::Rc, vec};
use core::cell::Cell;

mod attempt;
mod cache;
mod paths;

struct Fake;
impl Handles for Fake {
	type Reference = &'static str;
	/// The link's number.
	type Asking = u32;
	type Reached = &'static str;
	/// The link's number, once a view that wanted it wrote it there.
	type Wake = Rc<Cell<u32>>;
}
type Table = Following<Fake>;
type Out = Effects<Fake>;

fn table() -> Table {
	Following::new(KINDS.to_vec())
}
fn wanted(kind: &str, link: u32, depth: Depth) -> Wanted {
	Wanted::new(
		kind,
		&alloc::format!("ocapn://host.tcp-testing-only/s/{link}"),
		depth.word(),
	)
	.unwrap()
}
/// Want the terminal a numbered link names. True when the session asked
/// its host for it.
fn want(table: &mut Table, link: u32) -> Result<(FollowId, bool), Refusal> {
	want_at(table, link, Depth::Brief)
}
fn want_at(table: &mut Table, link: u32, depth: Depth) -> Result<(FollowId, bool), Refusal> {
	let mut asked = false;
	let ask = |_, _| {
		asked = true;
		link
	};
	let mut out = Out::default();
	let (id, wake) = table.want(wanted("terminal", link, depth), ask, &mut out)?;
	wake.set(link);
	assert!(out.left.is_empty() && out.retired.is_empty());
	Ok((id, asked))
}
/// Want a terminal no view wanted, as far as a host that answered.
fn followed(table: &mut Table, link: u32) -> FollowId {
	followed_at(table, link, Depth::Brief)
}
fn followed_at(table: &mut Table, link: u32, depth: Depth) -> FollowId {
	let (id, began) = want_at(table, link, depth).unwrap();
	assert!(began);
	table.reached(table.attempt(id), "reached").unwrap();
	let mut out = Out::default();
	table.answered(table.attempt(id), Some("terminal"), &mut out);
	assert_eq!(taken(&mut out), (vec![], vec![]));
	id
}
/// The views woken, and the follows let go: each one's link, what the
/// session held at its host, and whether that host is told.
type Gone = (u32, Option<&'static str>, bool);
fn taken(out: &mut Out) -> (Vec<u32>, Vec<Gone>) {
	let left = core::mem::take(&mut out.left)
		.into_iter()
		.map(|left| (left.asking, left.reached, left.unfollow));
	let woke = core::mem::take(&mut out.woke).into_iter().map(|wake| wake.get());
	(woke.collect(), left.collect())
}
fn send(table: &mut Table, id: FollowId, sent: &Sent<Terminal>, out: &mut Out) -> Result<(), Retired> {
	let beside = if matches!(sent, Sent::Snapshot(_)) {
		vec!["operate"]
	} else {
		vec![]
	};
	table.answered(table.attempt(id), Some("terminal"), out);
	let page = sent.encode().unwrap();
	let told = Told::Send {
		page: &page,
		last: true,
		beside,
	};
	table.told(table.attempt(id), Ok::<_, String>(told), out)
}
/// The host says the follow is over, in the line it refuses a follow with.
fn ended(table: &mut Table, id: FollowId, why: &str, out: &mut Out) -> Result<(), Retired> {
	table.told(table.attempt(id), Ok::<_, String>(Told::Ended { why }), out)
}
/// The host says the share was withdrawn.
fn over(table: &mut Table, id: FollowId, out: &mut Out) {
	ended(table, id, &FailureCode::LiveObjectGone.line("withdrawn"), out).unwrap();
}
fn snapshot(revision: u64) -> Sent<Terminal> {
	let state = fixtures::terminal(4);
	Sent::Snapshot(Snapshot { revision, state })
}
fn step(revision: u64, change: Change) -> Sent<Terminal> {
	let changes = vec![change];
	Sent::Step(Step { revision, changes })
}
fn close(table: &mut Table, id: FollowId, out: &mut Out) {
	send(table, id, &snapshot(0), out).unwrap();
	send(table, id, &step(1, Change::End(Status::Exited(0))), out).unwrap();
}
fn held(table: &Table, id: FollowId) -> (Option<Stopped>, Option<u64>, Option<Terminal>) {
	let view = table.view(id).unwrap();
	let copy = view
		.copy
		.map(|copy| (copy.revision, serde_json::from_slice(&copy.state).unwrap()));
	let (revision, state) = copy.unzip();
	(view.stopped, revision, state)
}

#[test]
fn a_session_follows_a_wanted_object_once_and_lets_it_go_with_its_last_view() {
	let mut table = table();
	assert!(table.follows.is_empty());
	let id = followed(&mut table, 1);
	assert_eq!(want(&mut table, 1), Ok((id, false)));
	assert_eq!(held(&table, id), (None, None, None));

	let mut out = Out::default();
	send(&mut table, id, &snapshot(0), &mut out).unwrap();
	send(&mut table, id, &step(1, Change::Write(b"ok\n".to_vec())), &mut out).unwrap();
	assert_eq!(taken(&mut out), (vec![1, 1], vec![]));
	let (stopped, revision, state) = held(&table, id);
	assert_eq!((stopped, revision), (None, Some(1)));
	assert_eq!(state.unwrap().bytes(), b"ok\n");

	// The same link at another depth is another follow.
	let (whole, _) = table
		.want(wanted("terminal", 1, Depth::Whole), |_, _| 9, &mut out)
		.unwrap();
	assert_ne!(whole, id);

	table.release(id, &mut out);
	assert_eq!(taken(&mut out), (vec![], vec![]));
	table.release(id, &mut out);
	assert_eq!(taken(&mut out), (vec![], vec![(1, Some("reached"), true)]));
	assert_eq!(table.view(id), Err(Refusal::Follow));
	table.release(id, &mut out);
	assert_eq!(taken(&mut out), (vec![], vec![]));
	// A follow let go before the session reached its host has nothing to
	// tell that host.
	table.release(whole, &mut out);
	assert_eq!(taken(&mut out), (vec![], vec![(9, None, false)]));
	assert_eq!(table.reached(table.attempt(whole), "late"), Err("late"));
	assert!(table.follows.is_empty());
}

#[test]
fn a_follow_stops_by_what_its_host_says_and_sends() {
	let mut table = table();
	let mut out = Out::default();

	let closed = followed(&mut table, 1);
	close(&mut table, closed, &mut out);
	assert_eq!(taken(&mut out), (vec![1, 1], vec![(1, Some("reached"), true)]));
	let (stopped, revision, state) = held(&table, closed);
	assert_eq!((stopped, revision), (Some(Stopped::Closed), Some(1)));
	assert_eq!(state.unwrap().status(), Status::Exited(0));
	// Whatever its host sends after, the follow is over.
	assert_eq!(send(&mut table, closed, &snapshot(2), &mut out), Err(Retired::Ended));

	let gone = followed(&mut table, 2);
	send(&mut table, gone, &snapshot(0), &mut out).unwrap();
	over(&mut table, gone, &mut out);
	assert_eq!(taken(&mut out), (vec![2, 2], vec![(2, Some("reached"), false)]));
	assert_eq!(held(&table, gone), (Some(Stopped::Gone), None, None));

	// A host that ends a follow for a limit of its own has withdrawn
	// nothing, so the copy stays and the link is not remembered as gone.
	let crowded = followed(&mut table, 5);
	send(&mut table, crowded, &snapshot(0), &mut out).unwrap();
	ended(&mut table, crowded, "the host is full", &mut out).unwrap();
	assert_eq!(taken(&mut out), (vec![5, 5], vec![(5, Some("reached"), false)]));
	let (stopped, revision, _) = held(&table, crowded);
	assert_eq!((stopped, revision), (Some(Stopped::Refused), Some(0)));

	let lost = followed(&mut table, 3);
	send(&mut table, lost, &snapshot(0), &mut out).unwrap();
	table.failed(table.attempt(lost), Failed::Lost, &mut out);
	assert_eq!(taken(&mut out), (vec![3, 3], vec![(3, Some("reached"), false)]));
	let (stopped, revision, _) = held(&table, lost);
	assert_eq!((stopped, revision), (Some(Stopped::Unreachable), Some(0)));
	// A stop is told once: nothing the host says after it changes the
	// stop or the copy it kept.
	assert_eq!(
		ended(
			&mut table,
			lost,
			&FailureCode::LiveObjectGone.line("withdrawn"),
			&mut out
		),
		Err(Retired::Ended)
	);
	assert_eq!(send(&mut table, lost, &snapshot(9), &mut out), Err(Retired::Ended));
	assert_eq!(taken(&mut out), (vec![], vec![]));
	let (stopped, revision, _) = held(&table, lost);
	assert_eq!((stopped, revision), (Some(Stopped::Unreachable), Some(0)));

	let (paused, _) = want(&mut table, 4).unwrap();
	let line = FailureCode::LiveObjectPaused.line("paused");
	table.failed(table.attempt(paused), Failed::Refused(Some(&line)), &mut out);
	assert_eq!(taken(&mut out), (vec![4], vec![(4, None, false)]));
	assert_eq!(held(&table, paused), (Some(Stopped::Paused), None, None));

	// A host that was asked and did not answer may follow on, so it is
	// told to let go. One the session never reached is told nothing.
	let (silent, _) = want(&mut table, 6).unwrap();
	table.reached(table.attempt(silent), "reached").unwrap();
	table.failed(table.attempt(silent), Failed::Unanswered, &mut out);
	assert_eq!(taken(&mut out), (vec![6], vec![(6, Some("reached"), true)]));
	let (nothing, _) = want(&mut table, 7).unwrap();
	table.failed(table.attempt(nothing), Failed::Nothing, &mut out);
	let (unreached, _) = want(&mut table, 8).unwrap();
	table.failed(table.attempt(unreached), Failed::Unreached, &mut out);
	// A host that answered and refused is not one that did not answer, and
	// neither is an address this session has no transport for.
	let (refused, _) = want(&mut table, 9).unwrap();
	table.failed(table.attempt(refused), Failed::Refused(None), &mut out);
	let (undialed, _) = want(&mut table, 10).unwrap();
	table.failed(table.attempt(undialed), Failed::Undialed, &mut out);
	let told = [7, 8, 9, 10].map(|object| (object, None, false));
	assert_eq!(taken(&mut out), (vec![7, 8, 9, 10], told.to_vec()));
	let stopped = [silent, nothing, unreached, refused, undialed].map(|id| held(&table, id).0);
	let read = [
		Stopped::Unreachable,
		Stopped::Gone,
		Stopped::Unreachable,
		Stopped::Refused,
		Stopped::Undialed,
	];
	assert_eq!(stopped, read.map(Some));
	assert!(out.retired.is_empty(), "none of these stops is a failure");
}

#[test]
fn a_view_that_wants_a_stopped_object_another_still_holds_asks_its_host_again() {
	let mut table = table();
	let mut out = Out::default();
	let id = followed(&mut table, 1);
	assert_eq!(want(&mut table, 1), Ok((id, false)));
	send(&mut table, id, &snapshot(0), &mut out).unwrap();
	// Half a send arrived before the connection ended.
	let page = [b'x'; PAGE_BYTES];
	let half = Told::Send {
		page: &page,
		last: false,
		beside: vec![],
	};
	table.told(table.attempt(id), Ok::<_, String>(half), &mut out).unwrap();
	table.failed(table.attempt(id), Failed::Lost, &mut out);
	taken(&mut out);

	// One view lets go and wants the object again while the other holds on.
	table.release(id, &mut out);
	let again = table.want(wanted("terminal", 1, Depth::Brief), |_, _| 7, &mut out);
	assert_eq!(again.map(|(id, _)| id), Ok(id));
	// Both views are told, and the copy stays until its host sends another.
	assert_eq!(taken(&mut out), (vec![1], vec![]));
	let (stopped, revision, _) = held(&table, id);
	assert_eq!((stopped, revision), (None, Some(0)));
	// The next send starts whole: the half that arrived went with the stop.
	table.reached(table.attempt(id), "again").unwrap();
	table.answered(table.attempt(id), Some("terminal"), &mut out);
	send(&mut table, id, &snapshot(2), &mut out).unwrap();
	assert_eq!(held(&table, id).1, Some(2));
	table.release(id, &mut out);
	table.release(id, &mut out);
	assert_eq!(taken(&mut out), (vec![1], vec![(7, Some("again"), true)]));

	// A stop that never changes again asks nobody, whoever wants it.
	let closed = followed(&mut table, 2);
	close(&mut table, closed, &mut out);
	assert_eq!(want(&mut table, 2), Ok((closed, false)));
	assert_eq!(held(&table, closed).0, Some(Stopped::Closed));
}

#[test]
fn a_host_that_sends_what_the_kind_refuses_retires_one_copy() {
	let mut table = table();
	let mut out = Out::default();

	// The host names another kind than the line did, and follows on.
	let (named, _) = want(&mut table, 1).unwrap();
	table.reached(table.attempt(named), "reached").unwrap();
	table.answered(table.attempt(named), Some("transcript"), &mut out);
	assert_eq!(core::mem::take(&mut out.retired), [Retired::Named]);
	assert_eq!(taken(&mut out), (vec![1], vec![(1, Some("reached"), true)]));
	assert_eq!(held(&table, named), (Some(Stopped::Retired), None, None));

	// A refused send is its own word to the host.
	let stale = followed(&mut table, 2);
	send(&mut table, stale, &snapshot(3), &mut out).unwrap();
	let again = send(&mut table, stale, &step(3, Change::Write(b"ok\n".to_vec())), &mut out);
	assert!(matches!(again, Err(Retired::Kind(_))));
	assert_eq!(again.as_ref().err(), core::mem::take(&mut out.retired).first());
	// What comes after the stop is refused, and is no second failure.
	assert_eq!(send(&mut table, stale, &snapshot(4), &mut out), Err(Retired::Ended));
	assert_eq!(
		table.told(table.attempt(stale), Err("no message"), &mut out),
		Err(Retired::Ended)
	);
	assert!(out.retired.is_empty());
	assert_eq!(taken(&mut out), (vec![2, 2], vec![(2, Some("reached"), false)]));
	assert_eq!(held(&table, stale), (Some(Stopped::Retired), None, None));

	let shapeless = followed(&mut table, 3);
	let refused = table.told(
		table.attempt(shapeless),
		Err("a follower takes no such message"),
		&mut out,
	);
	assert_eq!(
		refused,
		Err(Retired::Message("a follower takes no such message".into()))
	);
	assert_eq!(out.retired.len(), 1);
	// The other follows stand, and so does the session.
	let other = followed(&mut table, 4);
	send(&mut table, other, &snapshot(0), &mut out).unwrap();
	assert_eq!(held(&table, other).1, Some(0));
}

#[test]
fn a_closed_copy_and_a_gone_link_are_remembered_and_the_rest_ask_again() {
	let mut table = table();
	let mut out = Out::default();
	let closed = followed(&mut table, 1);
	close(&mut table, closed, &mut out);
	let gone = followed(&mut table, 2);
	over(&mut table, gone, &mut out);
	let lost = followed(&mut table, 3);
	table.failed(table.attempt(lost), Failed::Lost, &mut out);
	taken(&mut out);
	for id in [closed, gone, lost] {
		table.release(id, &mut out);
	}
	// Each stop let go what the session held, so a last view that goes
	// leaves nothing more to do.
	assert_eq!(taken(&mut out), (vec![], vec![]));

	assert_eq!(want(&mut table, 1), Ok((closed, true)));
	assert_eq!(held(&table, closed).0, None);
	assert_eq!(held(&table, closed).1, Some(1));
	assert_eq!(want(&mut table, 2), Ok((gone, true)));
	assert_eq!(held(&table, gone), (None, None, None));
	close(&mut table, closed, &mut out);
	over(&mut table, gone, &mut out);
	let (again, began) = want(&mut table, 3).unwrap();
	assert!(began && again != lost);

	// The oldest remembered goes first, and a view that wants it asks.
	table.release(gone, &mut out);
	table.release(closed, &mut out);
	let forgotten = |table: &mut Table, out: &mut Out, link: u32| {
		let id = followed(table, link);
		over(table, id, out);
		table.release(id, out);
	};
	for link in 2..MAX_REMEMBERED as u32 {
		forgotten(&mut table, &mut out, 100 + link);
	}
	// Wanting one again moves it behind the rest.
	assert_eq!(want(&mut table, 2), Ok((gone, true)));
	over(&mut table, gone, &mut out);
	table.release(gone, &mut out);
	taken(&mut out);
	// One more than the session remembers lets the oldest go.
	forgotten(&mut table, &mut out, 99);
	let (asked, began) = want(&mut table, 1).unwrap();
	assert!(began && asked != closed);
	assert_eq!(want(&mut table, 2), Ok((gone, true)));
}

#[test]
fn a_view_calls_a_control_its_copy_names_while_its_host_still_sends() {
	let mut table = table();
	let id = followed(&mut table, 1);
	assert!(table.view(id).unwrap().current.is_none());
	let mut out = Out::default();
	send(&mut table, id, &snapshot(0), &mut out).unwrap();
	let stamp = table.view(id).unwrap().current.unwrap();
	assert_eq!(table.control(id, stamp, Held(4)), Ok(&"operate"));
	send(&mut table, id, &step(1, Change::Write(b"next".to_vec())), &mut out).unwrap();
	assert_eq!(table.control(id, stamp, Held(4)), Ok(&"operate"));
	assert_eq!(table.control(id, stamp, Held(5)), Err(Refusal::Control));

	// The host is lost. The copy stays and still names the control, and no
	// view calls it.
	table.failed(table.attempt(id), Failed::Lost, &mut out);
	let (stopped, revision, _) = held(&table, id);
	assert_eq!((stopped, revision), (Some(Stopped::Unreachable), Some(1)));
	assert_eq!(table.control(id, stamp, Held(4)), Err(Refusal::Control));

	let mut gone = Out::default();
	table.release(id, &mut gone);
	assert_eq!(table.control(id, stamp, Held(4)), Err(Refusal::Follow));
}

#[test]
fn a_session_follows_a_bounded_count_and_no_kind_it_has_no_code_for() {
	let mut table = table();
	let mut out = Out::default();
	let ask = |_, _| unreachable!("nothing is asked for a kind with no code");
	assert_eq!(
		table.want(wanted("tape", 1, Depth::Brief), ask, &mut out).err(),
		Some(Refusal::Kind)
	);
	assert!(table.follows.is_empty());

	let ids: Vec<FollowId> = (0..MAX_FOLLOWS as u32).map(|link| followed(&mut table, link)).collect();
	assert_eq!(want(&mut table, 500), Err(Refusal::Full));
	// One more view of a follow the session has takes no place.
	assert_eq!(want(&mut table, 0), Ok((ids[0], false)));
	table.release(ids[0], &mut out);
	// A remembered follow holds no place among them.
	over(&mut table, ids[0], &mut out);
	table.release(ids[0], &mut out);
	let last = followed(&mut table, 500);
	assert_eq!(want(&mut table, 501), Err(Refusal::Full));
	// Its first view takes a place again, so it waits for one.
	assert_eq!(want(&mut table, 0), Err(Refusal::Full));
	table.release(last, &mut out);
	assert_eq!(want(&mut table, 0), Ok((ids[0], true)));

	// However few objects they are of, a session's views are counted.
	let mut table = self::table();
	let id = followed(&mut table, 0);
	for _ in 1..MAX_VIEWS {
		assert_eq!(want(&mut table, 0), Ok((id, false)));
	}
	assert_eq!(want(&mut table, 0), Err(Refusal::Full));
	assert_eq!(want(&mut table, 1), Err(Refusal::Full));
	table.release(id, &mut out);
	assert_eq!(want(&mut table, 1).map(|(_, asked)| asked), Ok(true));
}

#[test]
fn closing_lets_everything_go() {
	let mut table = table();
	let mut out = Out::default();
	let live = followed(&mut table, 1);
	let again = table.want(wanted("terminal", 1, Depth::Brief), |_, _| 1, &mut out);
	let (_, wake) = again.unwrap();
	let closed = followed(&mut table, 2);
	close(&mut table, closed, &mut out);
	let gone = followed(&mut table, 3);
	over(&mut table, gone, &mut out);
	table.release(gone, &mut out);
	taken(&mut out);

	table.close(&mut out);
	// A follow that is let go drops its wake, which ends each view's wait.
	assert_eq!(taken(&mut out), (vec![], vec![(1, Some("reached"), true)]));
	assert_eq!(Rc::strong_count(&wake), 1);
	assert!(table.follows.is_empty());
	assert_eq!(table.view(live), Err(Refusal::Follow));
}

#[test]
fn a_host_whose_connection_is_still_opening_is_asked_again_and_reached() {
	let mut table = table();
	let (id, began) = want(&mut table, 1).unwrap();
	assert!(began);
	// Nothing was asked. The view is told to ask again, never that its host
	// cannot be reached, and the session remembers nothing of the stop.
	let mut out = Out::default();
	table.failed(table.attempt(id), Failed::Opening, &mut out);
	assert_eq!(taken(&mut out), (vec![1], vec![(1, None, false)]));
	assert_eq!(held(&table, id), (Some(Stopped::Opening), None, None));
	assert!(Stopped::Opening.passes() && !Stopped::Opening.remembered());
	// The view asks again, and the host it reaches now is followed.
	assert_eq!(want(&mut table, 1), Ok((id, true)));
	table.reached(table.attempt(id), "reached").unwrap();
	table.answered(table.attempt(id), Some("terminal"), &mut out);
	send(&mut table, id, &snapshot(0), &mut out).unwrap();
	let (stopped, revision, _) = held(&table, id);
	assert_eq!((stopped, revision), (None, Some(0)));
	// A host that cannot be reached still stops as one.
	table.failed(table.attempt(id), Failed::Unreached, &mut out);
	let (stopped, revision, _) = held(&table, id);
	assert_eq!((stopped, revision), (Some(Stopped::Unreachable), Some(0)));
}

#[test]
fn a_hosts_refusal_reads_back_as_the_stop_it_means() {
	assert_eq!(
		Stopped::said(Some(&FailureCode::LiveObjectPaused.line("paused"))),
		Stopped::Paused
	);
	assert_eq!(
		Stopped::said(Some(&FailureCode::LiveObjectGone.line("withdrawn"))),
		Stopped::Gone
	);
	assert_eq!(Stopped::said(Some("the host is full")), Stopped::Refused);
	assert_eq!(Stopped::said(None), Stopped::Refused);
	for stopped in Stopped::ALL {
		assert_eq!(Stopped::named(stopped.word()), Some(stopped));
	}
	assert_eq!(Stopped::named("following"), None);
}

#[test]
fn a_view_wants_only_what_a_line_may_link_at_a_depth_a_session_follows() {
	let link = "ocapn://abc.tcp-testing-only/s/one";
	let wanted = Wanted::new("transcript", link, "whole").unwrap();
	assert_eq!(
		(wanted.root_kind().as_str(), wanted.link(), wanted.depth()),
		("transcript", link, Depth::Whole)
	);
	assert_eq!(
		Wanted::new("Bad Kind", link, "whole"),
		Err(Unwanted::Link(LineLinkInvalid::Kind))
	);
	assert_eq!(
		Wanted::new("transcript", "http://x/s/y", "whole"),
		Err(Unwanted::Link(LineLinkInvalid::LinkShape))
	);
	assert_eq!(Wanted::new("transcript", link, "deep"), Err(Unwanted::Depth));
}

#[test]
fn the_encoded_state_is_shared_only_while_multiple_views_hold_its_revision() {
	let mut table = table();
	let id = followed(&mut table, 1);
	let mut out = Out::default();
	send(&mut table, id, &snapshot(0), &mut out).unwrap();
	let first = table.view(id).unwrap();
	assert_eq!(table.encoded_bytes.get(), 0);

	assert_eq!(want(&mut table, 1), Ok((id, false)));
	assert_eq!(table.view(id), Ok(first.clone()));
	let bytes = table.encoded_bytes.get();
	assert!(bytes > 0);
	assert_eq!(table.view(id), Ok(first));
	assert_eq!(table.encoded_bytes.get(), bytes);

	send(&mut table, id, &step(1, Change::Write(b"next\n".to_vec())), &mut out).unwrap();
	assert_eq!(table.encoded_bytes.get(), 0);
	let (_, revision, terminal) = held(&table, id);
	assert_eq!(revision, Some(1));
	assert_eq!(terminal.unwrap().bytes(), b"next\n");
	assert!(table.encoded_bytes.get() > 0);

	table.release(id, &mut out);
	assert_eq!(table.encoded_bytes.get(), 0);
	assert_eq!(held(&table, id).1, Some(1));
	assert_eq!(table.encoded_bytes.get(), 0);
}
