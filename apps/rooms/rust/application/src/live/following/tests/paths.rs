//! Nested views follow the kinds and capabilities in validated parent copies.
use super::*;
use crate::live::{
	Linked, Live,
	transcript::{Body, Transcript},
};

fn child_state(table: &mut Table, id: FollowId, kind: &str, reference: &'static str, out: &mut Out) {
	table.answered(table.attempt(id), Some("transcript"), out);
	let mut state = Transcript::new(fixtures::head()).unwrap();
	let link = Linked {
		kind: fixtures::word(kind),
		reference: Held(4),
	};
	state.apply(fixtures::entry(0, "child", Body::Child(link))).unwrap();
	let page = Sent::Snapshot(Snapshot { revision: 0, state }).encode().unwrap();
	let told = Told::Send {
		page: &page,
		last: true,
		beside: vec!["steer", reference],
	};
	table.told(table.attempt(id), Ok::<_, String>(told), out).unwrap();
}

#[test]
fn a_new_child_uses_the_current_parent_binding_and_checks_its_role() {
	let mut table = table();
	let mut out = Out::default();
	let root = wanted("transcript", 1, Depth::Whole);
	let ask = |_, _| 7;
	let (parent, _) = table.want(root.clone(), ask, &mut out).unwrap();
	let child = root.clone().under(Held(4), "terminal").unwrap();
	let false_child = root.clone().under(Held(2), "terminal").unwrap();
	assert_eq!(table.want(child.clone(), ask, &mut out).err(), Some(Refusal::Under));
	child_state(&mut table, parent, "terminal", "first child", &mut out);
	let earlier = table.view(parent).unwrap().children.unwrap();
	assert_eq!(
		table.want_child(false_child, earlier, ask, &mut out).err(),
		Some(Refusal::Under)
	);
	let wrong_kind = root.clone().under(Held(4), "transcript").unwrap();
	let unasked = |_, _| unreachable!("the parent names a different kind");
	assert_eq!(
		table.want_child(wrong_kind, earlier, unasked, &mut out).err(),
		Some(Refusal::Under)
	);
	let stamp = table.view(parent).unwrap().current.unwrap();
	assert_eq!(table.control(parent, stamp, Held(4)), Err(Refusal::Control));

	let ask_first = |_, ask: Ask<&str>| {
		assert_eq!(ask.via, Via::Reference("first child"));
		7
	};
	let (first, _) = table.want_child(child.clone(), earlier, ask_first, &mut out).unwrap();
	table.failed(table.attempt(parent), Failed::Lost, &mut out);
	let view = table.view(parent).unwrap();
	assert!(view.copy.is_some());
	assert!(view.current.is_none());
	table.want(root, ask, &mut out).unwrap();
	assert_eq!(
		table.want_child(child.clone(), earlier, ask, &mut out).err(),
		Some(Refusal::Under)
	);

	child_state(&mut table, parent, "terminal", "replacement child", &mut out);
	let ask_new = |_, ask: Ask<&str>| {
		assert_eq!(ask.via, Via::Reference("replacement child"));
		8
	};
	assert_eq!(
		table.want_child(child.clone(), earlier, ask, &mut out).err(),
		Some(Refusal::Under)
	);
	let fresh = table.view(parent).unwrap().children.unwrap();
	let (new, _) = table.want_child(child.clone(), fresh, ask_new, &mut out).unwrap();
	assert_ne!(new, first);
	assert!(table.view(first).is_ok());
	table.release(first, &mut out);
	let (joined, _) = table
		.want_child(
			child,
			fresh,
			|_, _| unreachable!("the new child was already asked"),
			&mut out,
		)
		.unwrap();
	assert_eq!(joined, new);
}

#[test]
fn two_hops_require_the_whole_current_copy_at_each_level() {
	let mut table = table();
	let mut out = Out::default();
	let ask = |_, _| 7;
	let top = wanted("transcript", 1, Depth::Whole);
	let (top_id, _) = table.want(top.clone(), ask, &mut out).unwrap();
	child_state(&mut table, top_id, "transcript", "middle", &mut out);
	let middle_brief = wanted("transcript", 1, Depth::Brief)
		.under(Held(4), "transcript")
		.unwrap();
	let below = middle_brief.clone().under(Held(4), "terminal").unwrap();
	let top_stamp = table.view(top_id).unwrap().children.unwrap();
	let (brief, _) = table.want_child(middle_brief, top_stamp, ask, &mut out).unwrap();
	child_state(&mut table, brief, "terminal", "leaf", &mut out);
	let brief_stamp = table.view(brief).unwrap().children.unwrap();
	assert_eq!(
		table.want_child(below.clone(), brief_stamp, ask, &mut out).err(),
		Some(Refusal::Under)
	);

	let middle_whole = top.clone().under(Held(4), "transcript").unwrap();
	let (whole, _) = table
		.want_child(middle_whole.clone(), top_stamp, ask, &mut out)
		.unwrap();
	child_state(&mut table, whole, "terminal", "old leaf", &mut out);
	let whole_stamp = table.view(whole).unwrap().children.unwrap();
	let (old_leaf, _) = table.want_child(below.clone(), whole_stamp, ask, &mut out).unwrap();

	child_state(&mut table, top_id, "transcript", "new middle", &mut out);
	assert_eq!(
		table.want_child(middle_whole.clone(), top_stamp, ask, &mut out).err(),
		Some(Refusal::Under)
	);
	let new_top_stamp = table.view(top_id).unwrap().children.unwrap();
	let (new_middle, _) = table.want_child(middle_whole, new_top_stamp, ask, &mut out).unwrap();
	child_state(&mut table, new_middle, "terminal", "new leaf", &mut out);
	let new_middle_stamp = table.view(new_middle).unwrap().children.unwrap();
	let ask_new = |_, ask: Ask<&str>| {
		assert_eq!(ask.via, Via::Reference("new leaf"));
		8
	};
	let (new_leaf, _) = table
		.want_child(below.clone(), new_middle_stamp, ask_new, &mut out)
		.unwrap();
	assert_ne!(old_leaf, new_leaf);
	let (still_old, _) = table.want_child(below, whole_stamp, ask, &mut out).unwrap();
	assert_eq!(still_old, old_leaf);
}
