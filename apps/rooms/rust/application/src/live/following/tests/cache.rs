//! The encoding cache fills through ordinary view reads and releases on view loss.
use super::*;

#[test]
fn shared_encodings_fall_back_under_pressure_and_reuse_released_space() {
	use crate::live::{Live, terminal};

	let mut terminal = fixtures::terminal(4);
	let chunk = vec![b'x'; terminal::MAX_WRITE_BYTES];
	for _ in 0..terminal::MAX_BYTES / chunk.len() {
		terminal.apply(Change::Write(chunk.clone())).unwrap();
	}
	let snapshot = Sent::Snapshot(Snapshot {
		revision: 0,
		state: terminal,
	})
	.encode()
	.unwrap();
	let mut table = table();
	let mut out = Out::default();
	let mut first = None;
	let mut fallback = None;
	for link in 1..=MAX_FOLLOWS as u32 {
		let id = followed_at(&mut table, link, Depth::Whole);
		assert_eq!(want_at(&mut table, link, Depth::Whole), Ok((id, false)));
		let pages = snapshot.chunks(PAGE_BYTES);
		let count = pages.len();
		for (at, page) in pages.enumerate() {
			let last = at + 1 == count;
			let beside = if last { vec!["operate"] } else { vec![] };
			table
				.told(
					table.attempt(id),
					Ok::<_, String>(Told::Send { page, last, beside }),
					&mut out,
				)
				.unwrap();
		}
		out.woke.clear();
		let view = table.view(id).unwrap();
		assert!(
			view.copy
				.as_ref()
				.is_some_and(|copy| copy.state.len() >= terminal::MAX_BYTES)
		);
		assert!(table.encoded_bytes.get() <= MAX_ENCODED_BYTES);
		if table.follows[&id].encoded.borrow().is_none() {
			fallback = Some((id, view));
			break;
		}
		first.get_or_insert(id);
	}
	let (id, view) = fallback.expect("the aggregate budget is reached");
	let first = first.expect("the budget admitted a previous revision");
	let charged = table.encoded_bytes.get();
	table.release(first, &mut out);
	assert!(table.encoded_bytes.get() < charged);
	assert_eq!(table.view(id), Ok(view));
	assert!(table.follows[&id].encoded.borrow().is_some());
	assert!(table.encoded_bytes.get() <= MAX_ENCODED_BYTES);
}
