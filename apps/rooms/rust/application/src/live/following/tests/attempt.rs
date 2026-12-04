//! Attempt identity and revalidation of a remembered publication.
use super::*;

#[test]
fn a_new_attempt_reads_a_new_snapshot_and_only_its_own_callbacks() {
	let mut table = table();
	let mut out = Out::default();
	let id = followed(&mut table, 1);
	let old = table.attempt(id);
	send(&mut table, id, &snapshot(70), &mut out).unwrap();
	let stamp = table.view(id).unwrap().current.unwrap();
	table.failed(old, Failed::Lost, &mut out);

	assert_eq!(want(&mut table, 1), Ok((id, true)));
	let new = table.attempt(id);
	assert_ne!(old, new);
	assert_eq!(held(&table, id).1, Some(70));
	assert_eq!(table.control(id, stamp, Held(4)), Err(Refusal::Control));
	assert_eq!(table.reached(old, "old"), Err("old"));
	table.failed(old, Failed::Lost, &mut out);
	table.answered(old, Some("other"), &mut out);
	let page = snapshot(71).encode().unwrap();
	let input = Told::Send {
		page: &page,
		last: true,
		beside: vec!["old"],
	};
	assert_eq!(table.told(old, Ok::<_, String>(input), &mut out), Err(Retired::Ended));

	table.reached(new, "fresh").unwrap();
	table.answered(new, Some("terminal"), &mut out);
	send(&mut table, id, &snapshot(0), &mut out).unwrap();
	assert_eq!(held(&table, id).1, Some(0));
	assert_eq!(table.control(id, stamp, Held(4)), Err(Refusal::Control));
	let fresh = table.view(id).unwrap().current.unwrap();
	assert_eq!(table.control(id, fresh, Held(4)), Ok(&"operate"));

	// A same-revision resnapshot can replace a capability too.
	send(&mut table, id, &snapshot(0), &mut out).unwrap();
	assert_eq!(table.control(id, fresh, Held(4)), Err(Refusal::Control));
	assert!(out.retired.is_empty());
}

#[test]
fn a_first_snapshot_and_kind_answer_can_arrive_in_either_order() {
	use crate::live::Live;

	let mut state = fixtures::terminal(4);
	state.apply(Change::End(Status::Exited(0))).unwrap();
	let page = Sent::Snapshot(Snapshot { revision: 0, state }).encode().unwrap();
	let send_closed = || {
		Ok::<_, String>(Told::Send {
			page: &page,
			last: true,
			beside: vec![],
		})
	};

	for announced in [None, Some("terminal"), Some("transcript")] {
		let mut table = table();
		let mut out = Out::default();
		let (id, _) = want(&mut table, 1).unwrap();
		let attempt = table.attempt(id);
		if let Some(kind) = announced {
			table.told(attempt, send_closed(), &mut out).unwrap();
			let held = table.view(id).unwrap();
			assert!(held.current.is_none() && held.children.is_none() && held.copy.is_none());
			assert!(out.woke.is_empty());
			table.answered(attempt, Some(kind), &mut out);
		} else {
			table.answered(attempt, Some("terminal"), &mut out);
			assert!(out.woke.is_empty());
			table.told(attempt, send_closed(), &mut out).unwrap();
		}
		let held = table.view(id).unwrap();
		if announced == Some("transcript") {
			assert_eq!(held.stopped, Some(Stopped::Retired));
			assert!(held.copy.is_none() && held.children.is_none());
			assert_eq!(out.retired, [Retired::Named]);
		} else {
			assert_eq!(held.stopped, Some(Stopped::Closed));
			assert!(held.copy.is_some());
		}
		assert_eq!(out.woke.len(), 1);
	}
}

#[test]
fn an_unconfirmed_replacement_keeps_the_last_display_through_failure() {
	let mut table = table();
	let mut out = Out::default();
	let id = followed(&mut table, 1);
	let original = table.attempt(id);
	send(&mut table, id, &snapshot(70), &mut out).unwrap();
	table.failed(original, Failed::Lost, &mut out);

	assert_eq!(want(&mut table, 1), Ok((id, true)));
	let replacement = table.attempt(id);
	let page = snapshot(0).encode().unwrap();
	let staged = || {
		Ok::<_, String>(Told::Send {
			page: &page,
			last: true,
			beside: vec!["next"],
		})
	};
	table.told(replacement, staged(), &mut out).unwrap();
	assert_eq!(held(&table, id).1, Some(70));
	let view = table.view(id).unwrap();
	assert!(view.current.is_none() && view.children.is_none());

	table.failed(replacement, Failed::Unanswered, &mut out);
	assert_eq!(held(&table, id).1, Some(70));
	assert_eq!(table.view(id).unwrap().stopped, Some(Stopped::Unreachable));

	assert_eq!(want(&mut table, 1), Ok((id, true)));
	let next = table.attempt(id);
	table.answered(next, Some("terminal"), &mut out);
	assert_eq!(held(&table, id).1, Some(70));
	table.told(next, staged(), &mut out).unwrap();
	assert_eq!(held(&table, id).1, Some(0));
	let stamp = table.view(id).unwrap().current.unwrap();
	assert_eq!(table.control(id, stamp, Held(4)), Ok(&"next"));
}
