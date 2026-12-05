//! Bindings keep the target and authority from the revision that issued them.
use super::*;

#[test]
fn a_send_carries_one_reference_for_each_number_it_shows() {
	let (mut table, process, object, operating) = hosted();
	let watching = share_of(&mut table, process, object, &[]).unwrap();
	let (operator, _, first) = follows(&mut table, link(operating, object), 1).unwrap();
	let (_, _, plain) = follows(&mut table, link(watching, object), 2).unwrap();
	let mut out = Out::default();
	let mut minted = Vec::new();
	let sent = table.deliver(
		object,
		&first,
		|reach| {
			minted.push(reach);
			Some(reach)
		},
		&mut out,
	);
	let [one] = sent.as_slice() else {
		panic!("one delivery");
	};
	let control = number(&table, operating, object);
	assert_eq!(
		(one.follower, one.inbox, one.beside.as_slice()),
		(operator, 1, &[control][..])
	);
	// A share that leaves the control out is sent nothing beside the value,
	// and a second reader of the first share holds the reference it minted.
	let sent = table.deliver(object, &plain, |_| None, &mut out);
	assert!(sent[0].beside.is_empty());
	let (_, _, again) = follows(&mut table, link(operating, object), 3).unwrap();
	let sent = table.deliver(object, &again, |_| None, &mut out);
	assert_eq!((sent[0].inbox, sent[0].beside.as_slice()), (3, &[control][..]));
	assert_eq!(minted, [control]);
	assert!(out.is_empty());

	// A reference that cannot be made lets its follower go, and a share
	// that ended takes its references with it.
	let other = share_of(&mut table, process, object, &["operate"]).unwrap();
	let (_, _, unmade) = follows(&mut table, link(other, object), 4).unwrap();
	assert!(table.deliver(object, &unmade, |_| None, &mut out).is_empty());
	assert_eq!(ended(&out), (&[(4, Refusal::Full)][..], &[][..], &[][..]));
	table.unshare(process, operating, &mut Out::default()).unwrap();
	let late = table.deliver(object, &first, |_| None, &mut out);
	assert!(late.is_empty(), "its followers were let go with it");
}

#[test]
fn a_share_forgets_the_references_for_numbers_it_no_longer_shows() {
	let (mut table, process, object, share) = hosted();
	let (follower, _, first) = follows(&mut table, link(share, object), 1).unwrap();
	let mut minted = 0;
	let mut deliver = |table: &mut Table, send: &Outgoing| {
		let mut out = Out::default();
		let mint = |reach| {
			minted += 1;
			Some(reach)
		};
		assert_eq!(table.deliver(object, send, mint, &mut out).len(), 1, "it is kept");
		table.settled(object, follower, &mut out);
		minted
	};
	assert_eq!(deliver(&mut table, &first), 1);
	let former = number(&table, share, object);
	// Replacements release previous bindings even when the share has
	// plenty of room. The last replacement may reuse a number without
	// changing what the earlier holder was issued.
	for (at, number) in (100..100 + MAX_REFERENCES as u32).chain([4]).enumerate() {
		let renamed = Change::Control(control("operate", number));
		let mut out = apply(&mut table, process, object, 0, &renamed);
		let (_, send) = out.sends.pop().unwrap();
		assert_eq!(deliver(&mut table, &send), at + 2);
		assert_eq!(table.references[&object].len(), 1);
		assert_eq!(
			table.call(former, word("stop"), Vec::new(), 3, 0),
			Err((Refusal::Object, 3))
		);
	}
	let current = number(&table, share, object);
	assert_ne!(former, current);
	assert!(table.call(current, word("stop"), Vec::new(), 4, 0).is_ok());
}

#[test]
fn a_share_reaches_what_was_opened_under_its_object_and_nothing_beside_it() {
	let mut table = Hosting::new(KINDS.to_vec());
	let process = attached(&mut table, 1);
	let parent = linking(&mut table, process, None, "transcript");
	let share = share_of(&mut table, process, parent, &["operate"]).unwrap();
	let child = linking(&mut table, process, Some((parent, LINK)), "terminal");
	let beside = open(&mut table, process, None);
	assert_eq!(
		(table.child(parent, LINK), table.child(parent, Held(9))),
		(Some(child), None)
	);
	// A number leads nowhere until a send has shown it through the share.
	let unissued = linked(&table, share, parent);
	assert_eq!(following(&mut table, unissued, 1), Err(Refusal::Object));
	following(&mut table, link(share, parent), 1).unwrap();
	let under = linked(&table, share, parent);
	let grandchild = open(&mut table, process, Some((child, LINK)));
	following(&mut table, under, 1).unwrap();
	let lower = linked(&table, share, child);
	// Its kind says a number names another object, so it is no control,
	// with nothing opened under it or with something.
	let call = |table: &mut Table, reach| table.call(reach, word("stop"), Vec::new(), 2, 0);
	assert_eq!(call(&mut table, lower), Err((Refusal::Object, 2)));
	assert_eq!(call(&mut table, under), Err((Refusal::Object, 2)));
	let lowest = following(&mut table, lower, 1).unwrap();
	assert_eq!(
		receivers(&write(&mut table, process, grandchild)),
		[(grandchild, lowest)]
	);
	assert_eq!(following(&mut table, link(share, beside), 2), Err(Refusal::Object));
	assert_eq!(stop(&mut table, share, beside, 1), Err(Refusal::Object));
	// A control leads to no object, whatever was opened under its number.
	open(&mut table, process, Some((grandchild, Held(4))));
	assert_eq!(
		{
			let issued = number(&table, share, grandchild);
			following(&mut table, issued, 2)
		},
		Err(Refusal::Object)
	);
	stop(&mut table, share, grandchild, 2).unwrap();
	// A share of the child does not reach the object above it.
	let narrow = share_of(&mut table, process, child, &[]).unwrap();
	assert_eq!(following(&mut table, link(narrow, parent), 3), Err(Refusal::Object));

	// A number the share no longer shows leads nowhere, and whoever came by
	// it may still leave.
	let mut out = Out::default();
	let newer = fixtures::entry(1, "said", Body::Text("done".into()));
	let forgotten = transcript::Change::Forget { id: EntryId(0) };
	for change in [newer, forgotten] {
		let change = hosted::change::<Transcript>(&change).unwrap();
		table.change(process, parent, &change, 0, &mut out).unwrap();
	}
	assert_eq!(following(&mut table, under, 4), Err(Refusal::Object));
	assert!(table.unfollow(under, |inbox| *inbox == 1));

	let again = table.open(process, "terminal", &state(), Some((parent, LINK)), 0, &mut out);
	assert_eq!(again, Err(Refusal::Occupied));
	let other = attached(&mut table, 2);
	let foreign = table.open(other, "terminal", &state(), Some((parent, Held(2))), 0, &mut out);
	assert_eq!(foreign, Err(Refusal::Object));
}

#[test]
fn a_number_names_a_control_or_a_child_in_each_revision() {
	let mut table: Table = Hosting::new(KINDS.to_vec());
	let process = attached(&mut table, 1);
	let mut state = Transcript::new(fixtures::head()).unwrap();
	let child = Body::Child(Linked {
		kind: word("terminal"),
		reference: Held(2),
	});
	let shape = fixtures::entry(0, "child", child);
	assert_eq!(state.apply(shape), Err(transcript::Refusal::Reference));
	let encoded = hosted::state(&state).unwrap();
	let parent = table
		.open(process, "transcript", &encoded, None, 0, &mut Out::default())
		.unwrap();
	let steering = share_of(&mut table, process, parent, &["steer"]).unwrap();
	following(&mut table, link(steering, parent), 1).unwrap();
	let issued = table.reference_at(steering, parent, Held(2));
	assert_eq!(following(&mut table, issued, 1), Err(Refusal::Object));
	assert!(table.call(issued, word("stop"), Vec::new(), 3, 0).is_ok());
}

#[test]
fn a_control_is_called_only_through_a_share_a_send_showed_it_through() {
	let (mut table, process, object, operating) = hosted();
	let watching = share_of(&mut table, process, object, &[]).unwrap();
	assert_eq!(stop(&mut table, operating, object, 1), Err(Refusal::Object));
	following(&mut table, link(watching, object), 1).unwrap();
	following(&mut table, link(operating, object), 2).unwrap();
	assert_eq!(stop(&mut table, watching, object, 1), Err(Refusal::Object));
	stop(&mut table, operating, object, 2).unwrap();

	// A number the object no longer names is no control, and its new one
	// is a control once a send has shown it.
	let renamed = Change::Control(control("operate", 100));
	let out = apply(&mut table, process, object, 0, &renamed);
	assert_eq!(stop(&mut table, operating, object, 3), Err(Refusal::Object));
	let unissued = table.reference_at(operating, object, Held(100));
	assert_eq!(
		table.call(unissued, word("stop"), Vec::new(), 4, 0),
		Err((Refusal::Object, 4))
	);
	for (at, send) in &out.sends {
		table.deliver(*at, send, Some, &mut Out::default());
	}
	let fresh = table.reference_at(operating, object, Held(100));
	assert!(table.call(fresh, word("stop"), Vec::new(), 4, 0).is_ok());
	// The old number named again, as a control this share does not show.
	apply(&mut table, process, object, 0, &Change::Control(control("steer", 4)));
	assert_eq!(stop(&mut table, operating, object, 5), Err(Refusal::Object));
}
