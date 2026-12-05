//! What a session hosts at most: the places it gives, how long it keeps a
//! closed object, and how much of each thing it holds.
use super::*;

#[test]
fn a_closed_object_is_kept_for_a_bounded_time() {
	let (mut table, process, parent, share) = hosted();
	let child = open(&mut table, process, Some((parent, Held(4))));
	let lower = share_of(&mut table, process, child, &[]).unwrap();
	end(&mut table, process, parent, 10);
	// The object under it is open, so the closed one stays.
	assert_eq!(table.next_expiry(), None);
	let mut out = Out::default();
	table.expire(10 + KEEP_MS, &mut out);
	assert!(out.is_empty());

	end(&mut table, process, child, 20);
	assert_eq!(table.next_expiry(), Some(10 + KEEP_MS));
	table.expire(9 + KEEP_MS, &mut out);
	assert!(following(&mut table, link(lower, child), 1).is_ok());
	table.expire(10 + KEEP_MS, &mut out);
	assert_eq!(ended(&out), (&[(1, Refusal::Object)][..], &[share, lower][..], &[][..]));
	assert_eq!((table.kind(parent), table.kind(child)), (None, None));
	assert_eq!(table.next_expiry(), None);
}

#[test]
fn withdrawing_open_leaves_keeps_only_a_bounded_count_of_closed_ancestors() {
	let mut table: Table = Hosting::new(KINDS.to_vec());
	let process = attached(&mut table, 1);
	let mut roots = Vec::new();
	let mut leaves = Vec::new();
	for _ in 0..=MAX_KEPT / (MAX_DEPTH - 1) {
		let root = open(&mut table, process, None);
		let mut parent = root;
		for _ in 1..MAX_DEPTH {
			let child = open(&mut table, process, Some((parent, Held(0))));
			end(&mut table, process, parent, 0);
			parent = child;
		}
		roots.push(root);
		leaves.push(parent);
	}
	let oldest = roots[0];
	let share = share_of(&mut table, process, oldest, &[]).unwrap();
	following(&mut table, link(share, oldest), 1).unwrap();
	assert_eq!(table.next_expiry(), None);

	let mut out = Out::default();
	for leaf in leaves {
		table.withdraw(process, leaf, &mut out).unwrap();
	}
	assert!(table.objects.len() <= MAX_KEPT);
	assert_eq!(table.kind(oldest), None);
	assert_eq!(ended(&out), (&[(1, Refusal::Object)][..], &[share][..], &[][..]));
}

#[test]
fn a_session_hosts_a_bounded_count_of_everything() {
	let mut table: Table = Hosting::new(KINDS.to_vec());
	let process = attached(&mut table, 1);
	let mut out = Out::default();
	let opened: Vec<_> = (0..MAX_OPEN).map(|_| open(&mut table, process, None)).collect();
	let past = table.open(process, "terminal", &state(), None, 0, &mut out);
	assert_eq!(past, Err(Refusal::Full));
	for (at, id) in opened.iter().enumerate() {
		end(&mut table, process, *id, at as u64);
	}
	// One more closed than the table keeps, and the one closed longest goes.
	let late = open(&mut table, process, None);
	assert_eq!(table.kind(opened[0]), Some("terminal"));
	end(&mut table, process, late, 100);
	assert_eq!((table.kind(opened[0]), table.kind(opened[1])), (None, Some("terminal")));

	for _ in 0..MAX_SHARES {
		share_of(&mut table, process, late, &[]).unwrap();
	}
	assert_eq!(share_of(&mut table, process, late, &[]), Err(Refusal::Full));
	// A link that cannot be made shares nothing.
	let unlinked = table.share(
		process,
		opened[5],
		follow(&[]).share,
		None,
		|_| Err("no name"),
		|_, _| {},
		&mut out,
	);
	assert_eq!(unlinked, Ok(Err("no name")));
	table.unshare(process, ShareId(u64::MAX), &mut out).unwrap_err();

	let mut lowest = open(&mut table, process, None);
	for _ in 1..MAX_DEPTH {
		lowest = open(&mut table, process, Some((lowest, Held(0))));
	}
	let deeper = table.open(process, "terminal", &state(), Some((lowest, Held(0))), 0, &mut out);
	assert_eq!(deeper, Err(Refusal::Deep));

	// An access has one place.
	assert_eq!(
		placed(&mut table, 1),
		Ok(process),
		"asking again answers the same place"
	);
	let mut last = process;
	for who in 1..MAX_PROCESSES {
		assert_eq!(table.vacancies(), MAX_PROCESSES - who);
		last = attached(&mut table, who as u32 + 1);
	}
	assert_eq!(placed(&mut table, 0), Err(Refusal::Full));
	// One that went away with nothing kept leaves room for another, and
	// for the access it hosted under.
	table.gone(last, 0, &mut out);
	assert_eq!(table.which(|who| *who == MAX_PROCESSES as u32), None);
	let waiting = placed(&mut table, MAX_PROCESSES as u32).unwrap();
	// A place that cannot be made gives none up.
	assert_eq!(table.place(|_| false, || None).err(), Some(Refusal::Full));
	assert_eq!(placed(&mut table, MAX_PROCESSES as u32), Ok(waiting));
	// A place nothing attached at is given up for an access that asks.
	let next = placed(&mut table, 0).unwrap();
	assert_eq!(table.asks(waiting, |_| true), Err(Refusal::Process));
	assert_eq!(table.attach(waiting, |_| true, || 0), Err(Refusal::Process));
	assert_eq!((table.vacancies(), table.which(|who| *who == 0)), (0, Some((next, &0))));
}

#[test]
fn the_first_to_attach_at_a_place_is_its_process() {
	let mut table: Table = Hosting::new(KINDS.to_vec());
	let mut out = Out::default();
	let place = placed(&mut table, 1).unwrap();
	// Until one attaches, nothing is asked there.
	assert_eq!(table.asks(place, |_| true), Err(Refusal::Process));
	let unattached = table.open(place, "terminal", &state(), None, 0, &mut out);
	assert_eq!((unattached, table.attached(place)), (Err(Refusal::Process), None));

	table.attach(place, |_| false, || 7).unwrap();
	assert_eq!(table.asks(place, |attached| *attached == 7), Ok(()));
	assert_eq!(table.asks(place, |attached| *attached == 8), Err(Refusal::Attached));
	assert_eq!(
		table.attach(place, |attached| *attached == 8, || 8),
		Err(Refusal::Attached)
	);
	assert_eq!(table.attached(place), Some(&7));
	// The process attaches again to change what is held for it.
	table.attach(place, |attached| *attached == 7, || 9).unwrap();
	assert_eq!(table.attached(place), Some(&9));

	let object = open(&mut table, place, None);
	table.gone(place, 0, &mut out);
	assert_eq!(table.kind(object), Some("terminal"));
	assert_eq!(table.attach(place, |_| true, || 7), Err(Refusal::Process));
	assert_eq!(
		(table.asks(place, |_| true), table.attached(place)),
		(Err(Refusal::Process), None)
	);
}

#[test]
fn a_session_and_each_share_admit_a_bounded_count_of_follows() {
	use crate::live::source::MAX_FOLLOWERS;
	let mut table: Table = Hosting::new(KINDS.to_vec());
	let process = attached(&mut table, 1);
	// As many shares as fill the session when each is followed to its
	// bound, and one more.
	let mut reaches = Vec::new();
	for _ in 0..=MAX_FOLLOWS.div_ceil(MAX_FOLLOWERS) {
		let object = open(&mut table, process, None);
		for _ in 0..MAX_FOLLOWERS.div_ceil(MAX_SHARE_FOLLOWS) {
			reaches.push(link(share_of(&mut table, process, object, &[]).unwrap(), object));
		}
	}
	let spare = reaches.split_off(MAX_FOLLOWS.div_ceil(MAX_SHARE_FOLLOWS))[0];
	let mut out = Out::default();
	let mut follow = |table: &mut Table, reach: Reach, inbox: u32| {
		let followed = table.follow(reach, Depth::Brief, |_| false, || inbox, &mut out);
		followed.map(|_| ())
	};
	// One share holds a bounded count whoever follows through it, while
	// the session has room.
	let first = reaches[0];
	for reader in (0..).take(MAX_SHARE_FOLLOWS) {
		follow(&mut table, first, reader).unwrap();
	}
	assert_eq!(follow(&mut table, first, u32::MAX), Err(Refusal::Full));
	// The other shares are followed until the session is full, and then
	// a share that holds none is refused.
	for reach in &reaches[1..] {
		for _ in 0..MAX_SHARE_FOLLOWS {
			follow(&mut table, *reach, 0).unwrap();
		}
	}
	assert_eq!(follow(&mut table, spare, 0), Err(Refusal::Full));
	// One that stops following leaves room in its share and in the
	// session, for one follow.
	assert!(table.unfollow(first, |held| *held == 0));
	assert!(follow(&mut table, first, 0).is_ok());
	assert_eq!(follow(&mut table, first, 0), Err(Refusal::Full));
}

#[test]
fn open_descendants_cannot_push_residency_past_the_object_limit() {
	let mut table: Table = Hosting::new(KINDS.to_vec());
	let process = attached(&mut table, 1);
	let mut out = Out::default();
	let mut roots = Vec::new();
	let mut leaves = Vec::new();
	for _ in 0..MAX_RESIDENT / MAX_DEPTH {
		let root = open(&mut table, process, None);
		let mut parent = root;
		for _ in 1..MAX_DEPTH {
			let child = open(&mut table, process, Some((parent, Held(0))));
			end(&mut table, process, parent, 0);
			parent = child;
		}
		roots.push(root);
		leaves.push(parent);
	}
	assert_eq!(table.objects.len(), MAX_RESIDENT);
	assert_eq!(table.open_count(), roots.len());
	assert_eq!(
		table.open(process, "terminal", &state(), None, 1, &mut out),
		Err(Refusal::Full)
	);
	assert!(out.is_empty());

	end(&mut table, process, leaves[0], 2);
	assert_eq!(
		table.open(process, "unknown", &state(), None, 3, &mut out),
		Err(Refusal::NoKind)
	);
	assert_eq!(table.kind(roots[0]), Some("terminal"));
	let child = open(&mut table, process, Some((roots[0], Held(1))));
	assert_eq!(table.child(roots[0], Held(1)), Some(child));
	assert_eq!(table.objects.len(), MAX_RESIDENT - MAX_DEPTH + 2);
	assert!(roots.iter().all(|id| table.kind(*id).is_some()));
}

#[test]
fn a_call_no_one_settles_is_refused_once_no_caller_waits() {
	let (mut table, process, object, operating) = hosted();
	following(&mut table, link(operating, object), 1).unwrap();
	let called = stop(&mut table, operating, object, 7).unwrap();
	assert_eq!(table.next_expiry(), Some(MAX_CALL_MS));
	assert_eq!(table.calls(process, MAX_CALLS).unwrap().len(), 1);
	let mut out = Out::default();
	table.expire(MAX_CALL_MS - 1, &mut out);
	assert!(out.is_empty());
	table.expire(MAX_CALL_MS, &mut out);
	assert_eq!(ended(&out), (&[][..], &[][..], &[(7, Refusal::Unsettled)][..]));
	assert_eq!(table.settle(process, called, Ok(b"")).err(), Some(Refusal::Call));
	assert_eq!(table.next_expiry(), None);
}

#[test]
fn one_connection_holds_a_bounded_part_of_a_share() {
	let (mut table, _, object, operating) = hosted();
	let reach = link(operating, object);
	let mut out = Out::default();
	let first = |held: &u32| *held / 10_000 == 1;
	for i in 0..MAX_CONNECTION_FOLLOWS {
		let inbox = 10_000 + u32::try_from(i).unwrap();
		table.follow(reach, Depth::Brief, first, || inbox, &mut out).unwrap();
	}
	let again = table.follow(reach, Depth::Brief, first, || 19_999, &mut out);
	assert_eq!(again.err(), Some(Refusal::Full), "one connection holds no more");
	let second = |held: &u32| *held / 10_000 == 2;
	assert!(table.follow(reach, Depth::Brief, second, || 20_000, &mut out).is_ok());
}

#[test]
fn a_process_that_keeps_more_pays_for_its_own_room() {
	let mut table: Table = Hosting::new(KINDS.to_vec());
	let steady = attached(&mut table, 1);
	let kept = open(&mut table, steady, None);
	let share = share_of(&mut table, steady, kept, &[]).unwrap();
	end(&mut table, steady, kept, 0);
	following(&mut table, link(share, kept), 30).unwrap();
	let busy = attached(&mut table, 2);
	for at in 1..=(2 * MAX_KEPT) as u64 {
		let id = open(&mut table, busy, None);
		let out = end(&mut table, busy, id, at);
		assert!(out.dropped.is_empty(), "a follower of another process was let go");
	}
	assert_eq!(table.kind(kept), Some("terminal"));
	assert!(table.objects.len() <= MAX_RESIDENT);
}

#[test]
fn room_to_open_comes_from_the_process_that_keeps_the_most() {
	let mut table: Table = Hosting::new(KINDS.to_vec());
	let steady = attached(&mut table, 1);
	let kept = open(&mut table, steady, None);
	let share = share_of(&mut table, steady, kept, &[]).unwrap();
	end(&mut table, steady, kept, 0);
	following(&mut table, link(share, kept), 30).unwrap();
	let busy = attached(&mut table, 2);
	let oldest = open(&mut table, busy, None);
	end(&mut table, busy, oldest, 1);
	for at in 2..MAX_KEPT as u64 {
		let id = open(&mut table, busy, None);
		end(&mut table, busy, id, at);
	}
	// Closed parents of open objects are kept too, so the table fills
	// while fewer than `MAX_OPEN` are open.
	while table.objects.len() < MAX_RESIDENT {
		let parent = open(&mut table, busy, None);
		open(&mut table, busy, Some((parent, Held(0))));
		end(&mut table, busy, parent, MAX_KEPT as u64);
	}
	assert!(table.open_count() < MAX_OPEN);
	let mut out = Out::default();
	table
		.open(steady, "terminal", &state(), None, MAX_KEPT as u64, &mut out)
		.unwrap();
	assert!(out.dropped.is_empty(), "a follower of another process was let go");
	assert_eq!((table.kind(kept), table.kind(oldest)), (Some("terminal"), None));
	assert_eq!(table.objects.len(), MAX_RESIDENT);
}
