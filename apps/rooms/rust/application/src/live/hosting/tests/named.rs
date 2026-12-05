//! A share a process names keeps one link: a later share by the same name
//! replaces it, and a name a running process holds is refused to another.
use super::*;

/// Share `object` by `name`, and hand back the share and the link the new
/// one was handed to release.
fn named(
	table: &mut Table,
	process: ProcessId,
	object: ObjectId,
	name: u8,
	out: &mut Out,
) -> Result<(ShareId, Option<ShareId>), Refusal> {
	let mut released = None;
	let shared = table.share(
		process,
		object,
		follow(&["operate"]).share,
		Some(name),
		|reach, old| {
			released = old;
			Ok::<_, ()>(reach.share)
		},
		out,
	)?;
	Ok((shared.unwrap(), released))
}

#[test]
fn a_named_share_replaces_the_one_before_it_and_lets_its_readers_go() {
	let mut table = Hosting::new(KINDS.to_vec());
	let process = attached(&mut table, 1);
	let object = open(&mut table, process, None);
	let mut out = Out::default();
	let (first, released) = named(&mut table, process, object, 9, &mut out).unwrap();
	assert_eq!(released, None);
	following(&mut table, link(first, object), 30).unwrap();
	let (second, released) = named(&mut table, process, object, 9, &mut out).unwrap();
	assert_eq!(released, Some(first), "the new share is handed the old link to release");
	assert_ne!(second, first);
	assert_eq!(ended(&out), (&[(30, Refusal::Replaced)][..], &[][..], &[][..]));
	assert_eq!(follows(&mut table, link(first, object), 31).err(), Some(Refusal::Share));
	following(&mut table, link(second, object), 31).unwrap();
	// Another name is another link.
	let (other, released) = named(&mut table, process, object, 8, &mut Out::default()).unwrap();
	assert_eq!((released, other == second), (None, false));
}

#[test]
fn a_process_that_took_a_gone_ones_place_takes_its_named_share() {
	let mut table = Hosting::new(KINDS.to_vec());
	let before = attached(&mut table, 1);
	let object = open(&mut table, before, None);
	let (first, _) = named(&mut table, before, object, 9, &mut Out::default()).unwrap();
	let running = attached(&mut table, 2);
	let theirs = open(&mut table, running, None);
	assert_eq!(
		named(&mut table, running, theirs, 9, &mut Out::default()),
		Err(Refusal::Named)
	);
	following(&mut table, link(first, object), 30).unwrap();
	table.gone(before, 5, &mut Out::default());
	let after = attached(&mut table, 1);
	let again = open(&mut table, after, None);
	let mut out = Out::default();
	let (second, released) = named(&mut table, after, again, 9, &mut out).unwrap();
	assert_eq!(released, Some(first));
	assert_eq!(ended(&out).0, &[(30, Refusal::Replaced)][..]);
	following(&mut table, link(second, again), 31).unwrap();
}

#[test]
fn a_named_share_that_could_not_be_linked_leaves_its_name_free() {
	let mut table = Hosting::new(KINDS.to_vec());
	let process = attached(&mut table, 1);
	let object = open(&mut table, process, None);
	let (first, _) = named(&mut table, process, object, 9, &mut Out::default()).unwrap();
	let failed = table.share(
		process,
		object,
		follow(&[]).share,
		Some(9),
		|_, old| Err(old),
		&mut Out::default(),
	);
	assert_eq!(
		failed,
		Ok(Err(Some(first))),
		"the old link was handed over before the new one failed"
	);
	let (_, released) = named(&mut table, process, object, 9, &mut Out::default()).unwrap();
	assert_eq!(released, None);
}

#[test]
fn only_the_current_observation_waits_and_a_lost_object_keeps_its_share() {
	let (mut table, process, object, share) = hosted();
	let mut out = Out::default();
	let issue = Ok::<_, ()>;
	let old = table.share_lifetime(process, share, issue, &mut out).unwrap().unwrap();
	table.observe_lifetime(old, 1, &mut out);
	assert!(out.is_empty());
	assert_eq!(
		table.share_lifetime(process, share, |_| Err::<(), _>(()), &mut out),
		Ok(Err(()))
	);
	assert!(out.is_empty());
	let current = table.share_lifetime(process, share, issue, &mut out).unwrap().unwrap();
	assert_eq!(out.ended, [1]);
	table.observe_lifetime(current, 2, &mut out);
	table.observe_lifetime(old, 3, &mut out);
	table.observe_lifetime(current, 4, &mut out);
	assert_eq!(out.ended, [1, 3, 2]);
	table.gone(process, 10, &mut out);
	assert_eq!(out.ended, [1, 3, 2, 4]);
	assert!(out.withdrawn.is_empty());
	assert!(following(&mut table, link(share, object), 10).is_ok());
	table.observe_lifetime(current, 5, &mut out);
	assert_eq!(out.ended, [1, 3, 2, 4, 5]);
}

#[test]
fn unsharing_or_replacing_a_name_ends_the_wait_for_that_share() {
	let (mut table, process, object, _) = hosted();
	let mut out = Out::default();
	let (first, _) = named(&mut table, process, object, 9, &mut out).unwrap();
	let wait = |table: &mut Table, share, answer, out: &mut Out| {
		let lifetime = table.share_lifetime(process, share, Ok::<_, ()>, out).unwrap().unwrap();
		table.observe_lifetime(lifetime, answer, out);
	};
	wait(&mut table, first, 1, &mut out);
	let (next, _) = named(&mut table, process, object, 9, &mut out).unwrap();
	assert_eq!(out.ended, [1]);
	wait(&mut table, next, 2, &mut out);
	table.unshare(process, next, &mut out).unwrap();
	assert_eq!(out.ended, [1, 2]);
}

#[test]
fn only_an_owned_open_object_can_supply_a_publication_lifetime() {
	let (mut table, process, object, share) = hosted();
	let other = attached(&mut table, 9);
	let mut out = Out::default();
	assert_eq!(
		table.share_lifetime(other, share, Ok::<_, ()>, &mut out),
		Err(Refusal::Object)
	);
	let lifetime = table
		.share_lifetime(process, share, Ok::<_, ()>, &mut out)
		.unwrap()
		.unwrap();
	table.observe_lifetime(lifetime, 1, &mut out);
	table
		.change(process, object, &change(&Change::End(Status::Lost)), 19, &mut out)
		.unwrap();
	assert_eq!(out.ended, [1]);
	assert!(out.withdrawn.is_empty());
	assert_eq!(
		table.share_lifetime(process, share, Ok::<_, ()>, &mut out),
		Err(Refusal::Gone)
	);
}
