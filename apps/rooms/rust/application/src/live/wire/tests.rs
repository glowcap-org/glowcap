//! Pages and the references beside them, with a terminal as the kind.
use super::*;
use crate::live::{
	fixtures, laws,
	terminal::{Change, MAX_WRITE_BYTES, Terminal},
};
use alloc::{vec, vec::Vec};

/// A snapshot of a terminal holding `writes` full writes and one control.
fn snapshot(writes: usize) -> Sent<Terminal> {
	let mut state = fixtures::terminal(7);
	for _ in 0..writes {
		state.apply(Change::Write(vec![b'a'; MAX_WRITE_BYTES])).unwrap();
	}
	Sent::Snapshot(Snapshot { revision: 3, state })
}

fn read(bytes: &[u8], beside: Vec<&'static str>) -> Result<Received<Terminal, &'static str>, Invalid> {
	laws::read(bytes, &beside)
}

#[test]
fn a_send_travels_as_full_pages_and_a_last_one_with_its_references() {
	let sent = snapshot(8);
	let bytes = sent.encode().unwrap();
	let sizes: Vec<_> = pages(&bytes).map(|(page, last)| (page.len(), last)).collect();
	assert_eq!(sizes.len(), 3);
	assert!(
		sizes[..2].iter().all(|page| *page == (PAGE_BYTES, false)) && sizes[2].1,
		"{sizes:?}"
	);
	let received = read(&bytes, vec!["the control"]).unwrap();
	assert_eq!(received.sent, sent);
	assert_eq!(received.references, [(Held(7), "the control")]);

	// A send of one page reads the same way.
	let small = snapshot(0);
	let received = read(&small.encode().unwrap(), vec!["the control"]).unwrap();
	assert_eq!(received.sent, small);
}

#[test]
fn a_page_out_of_shape_is_refused_and_drops_what_was_gathered() {
	let full = vec![b' '; PAGE_BYTES];
	for (page, last) in [
		(&full[1..], false),
		(&[][..], false),
		(&[][..], true),
		(&[full.as_slice(), b" "].concat()[..], true),
	] {
		let mut assembly = Assembly::<Terminal>::default();
		assert_eq!(assembly.push::<()>(&full, false, Vec::new()), Ok(None));
		assert_eq!(assembly.gathered(), PAGE_BYTES);
		assert_eq!(assembly.push::<()>(page, last, Vec::new()), Err(Invalid::Page));
		assert_eq!(assembly.gathered(), 0);
	}
}

#[test]
fn a_send_past_its_kinds_bound_is_refused_before_it_is_held() {
	let full = vec![b' '; PAGE_BYTES];
	let mut assembly = Assembly::<Terminal>::default();
	let mut pushed = 0;
	let refused = loop {
		match assembly.push::<()>(&full, false, Vec::new()) {
			Ok(_) => pushed += 1,
			Err(invalid) => break invalid,
		}
		assert!(assembly.gathered() <= Terminal::MAX_SENT_BYTES);
	};
	assert_eq!(
		(refused, pushed),
		(Invalid::Size, Terminal::MAX_SENT_BYTES / PAGE_BYTES)
	);
	assert_eq!(assembly.gathered(), 0);

	// A source refuses the same send before it leaves.
	let many = Sent::<Terminal>::Step(Step {
		revision: 1,
		changes: vec![Change::Write(vec![0; MAX_WRITE_BYTES]); 40],
	});
	assert_eq!(many.encode(), Err(Invalid::Size));
}

#[test]
fn a_send_needs_one_reference_for_each_number_beside_its_last_page() {
	let bytes = snapshot(8).encode().unwrap();
	assert_eq!(read(&bytes, Vec::new()), Err(Invalid::References));
	assert_eq!(read(&bytes, vec!["one", "two"]), Err(Invalid::References));
	let mut assembly = Assembly::<Terminal>::default();
	let (first, _) = pages(&bytes).next().unwrap();
	assert_eq!(assembly.push(first, false, vec!["early"]), Err(Invalid::References));
	assert_eq!(assembly.gathered(), 0);
}

#[test]
fn bytes_that_are_not_a_send_of_the_kind_are_refused() {
	let good = snapshot(0).encode().unwrap();
	let text = core::str::from_utf8(&good).unwrap();
	let other = [
		"{}".into(),
		"[1]".into(),
		alloc::format!("{text} {text}"),
		text.replacen("\"snapshot\"", "\"picture\"", 1),
		text.replacen("\"revision\"", "\"more\":1,\"revision\"", 1),
		text.replacen("\"title\"", "\"more\":1,\"title\"", 1),
		text.replacen("\"word\"", "\"more\":1,\"word\"", 1),
	];
	for bytes in other {
		assert_ne!(bytes, text);
		assert_eq!(
			read(bytes.as_bytes(), vec!["the control"]),
			Err(Invalid::Value),
			"{bytes}"
		);
	}
}
