//! Each value a session, a process, and a reader say reads back as it was
//! written, and a malformed one is refused.
use super::*;
use rooms_application::live::following::MAX_UNDER;

fn word(text: &str) -> Word {
	Word::new(text).unwrap()
}

#[test]
fn a_call_and_a_share_answer_read_back_as_written() {
	let sent = Call {
		id: CallId(u64::MAX),
		share: ShareId(2),
		object: ObjectId(3),
		control: Held(u32::MAX),
		verb: word("stop"),
		body: vec![0, 1],
	};
	assert_eq!(read_call(&call(&sent)), Ok(sent));
	let answer = shared(ShareId(7), "name".into());
	assert_eq!(read_shared(&answer), Ok((ShareId(7), "name")));
}

#[test]
fn a_value_of_the_wrong_shape_is_refused() {
	let mut args = call(&Call {
		id: CallId(0),
		share: ShareId(0),
		object: ObjectId(0),
		control: Held(0),
		verb: word("stop"),
		body: Vec::new(),
	});
	args[4] = number(u64::from(u32::MAX) + 1);
	assert_eq!(read_call(&args), Err(Invalid::Arguments));
	args[3] = Argument::Integer(-1);
	assert_eq!(read_call(&args), Err(Invalid::Arguments));
	assert_eq!(read_shared(&Argument::List(vec![number(1)])), Err(Invalid::Arguments));
	assert_eq!(
		read_page(&[Argument::Bytes(Vec::new())]).err(),
		Some(Invalid::Arguments)
	);
}

#[test]
fn a_page_reads_back_as_written() {
	let mut page = Page::new(b"ab", true);
	let read = read_page(page.beside(&[])).map(|(bytes, last, beside)| (bytes.to_vec(), last, beside.len()));
	assert_eq!(read, Ok((b"ab".to_vec(), true, 0)));
}

#[test]
fn a_request_names_a_known_verb_with_the_values_it_takes() {
	let none = FromProcess::read(None, &[]).err();
	assert_eq!(none, Some(Invalid::Verb));
	let unknown = FromProcess::read(Some("follow"), &[]).err();
	assert_eq!(unknown, Some(Invalid::Verb));
	for verb in FromProcess::VERBS {
		assert_eq!(FromProcess::read(Some(verb), &[]).err(), Some(Invalid::Arguments));
	}
	let linking = FromProcess::Link {
		object: ObjectId(2),
		held: Held(u32::MAX),
		target: ObjectId(5),
	};
	let settling = FromProcess::Settle {
		call: CallId(3),
		outcome: Err("no"),
	};
	let secret = [7; NAME_BYTES];
	let sharing = |named| FromProcess::Share {
		object: ObjectId(1),
		shown: Share {
			detail: Detail::Full,
			controls: Controls::new([word("steer"), word("operate")]).unwrap(),
		},
		named,
	};
	for asked in [linking, settling, sharing(None), sharing(Some(&secret))] {
		let (verb, args) = asked.write();
		assert_eq!(FromProcess::read(Some(verb), &args), Ok(asked));
	}
	let (verb, mut args) = sharing(Some(&secret)).write();
	args[1] = Argument::Bytes(vec![7; NAME_BYTES - 1]);
	assert_eq!(FromProcess::read(Some(verb), &args).err(), Some(Invalid::Arguments));
	assert_eq!(FromReader::read(Some("open"), &[]).err(), Some(Invalid::Verb));
	assert_eq!(FromReader::read(Some(CALL), &[]).err(), Some(Invalid::Arguments));
	for asked in [FromView::Read, FromView::Release] {
		let (verb, args) = asked.write();
		assert_eq!(FromView::read(Some(verb), &args), Ok(asked));
		let more = FromView::read(Some(verb), &[Argument::Void]).err();
		assert_eq!(more, Some(Invalid::Arguments));
	}
	assert_eq!(FromView::read(Some(FOLLOW), &[]).err(), Some(Invalid::Verb));
	let called = FromView::Call {
		stamp: ControlStamp::from_words([0, 1, 2]),
		control: Held(4),
		verb: word("stop"),
		body: b"now",
	};
	let (verb, mut args) = called.write();
	assert_eq!(FromView::read(Some(verb), &args), Ok(called));
	args[1] = number(u64::from(u32::MAX) + 1);
	assert_eq!(FromView::read(Some(verb), &args).err(), Some(Invalid::Arguments));
	assert_eq!(read_outcome(outcome(b"done")), Ok(b"done".to_vec()));
	assert_eq!(read_outcome(Argument::Void), Err(Invalid::Arguments));
}

#[test]
fn what_a_view_names_and_what_it_reads_come_back_as_written() {
	let named = Wanted::new("transcript", "ocapn://host.tcp-testing-only/s/name", "whole").unwrap();
	assert_eq!(read_wanted(&wanted(&named, None)), Ok((named.clone(), None)));
	// A view names only what a line may link.
	for (at, bad) in [(0, "Not A Word"), (1, "https://host/s/name"), (2, "deep")] {
		let mut args = wanted(&named, None);
		args[at] = Argument::String(bad.into());
		assert_eq!(read_wanted(&args), Err(Invalid::Arguments));
	}
	assert_eq!(read_wanted(&wanted(&named, None)[..2]), Err(Invalid::Arguments));
	// Each step beneath the link is a number and a kind, to a bound.
	let deep = named.clone().under(Held(2), "transcript").unwrap();
	let deep = deep.under(Held(u32::MAX), "terminal").unwrap();
	let parent = Some(ChildStamp::from_words([0, 1, 2]));
	assert_eq!(read_wanted(&wanted(&deep, parent)), Ok((deep.clone(), parent)));
	assert_eq!(read_wanted(&wanted(&deep, None)), Err(Invalid::Arguments));
	let args = wanted(&deep, parent);
	assert_eq!(read_wanted(&args[..args.len() - 1]), Err(Invalid::Arguments));
	let mut args = wanted(&deep, parent);
	args[4] = number(u64::from(u32::MAX) + 1);
	assert_eq!(read_wanted(&args), Err(Invalid::Arguments));
	let mut args = wanted(&deep, parent);
	args[5] = Argument::String("Not A Word".into());
	assert_eq!(read_wanted(&args), Err(Invalid::Arguments));
	let full = (0..MAX_UNDER).try_fold(named.clone(), |wanted, _| wanted.under(Held(7), "terminal"));
	let mut args = wanted(&full.unwrap(), parent);
	args.extend([number(9), Argument::String("terminal".into())]);
	assert_eq!(read_wanted(&args), Err(Invalid::Arguments));

	let copy = Some(Snapshot {
		revision: u64::MAX,
		state: b"{}".to_vec(),
	});
	for stopped in [None, Some(Stopped::Paused)] {
		for copy in [None, copy.clone()] {
			let children = copy.as_ref().and(parent);
			let current = copy
				.as_ref()
				.filter(|_| stopped.is_none())
				.map(|_| ControlStamp::from_words([5, 4, 3]));
			let read = View {
				stopped,
				copy,
				current,
				children,
			};
			assert_eq!(read_view(view(read.clone())), Ok(Some(read)));
		}
	}
	assert_eq!(read_view(Argument::Void), Ok(None));
	let unknown = Argument::List(vec![Argument::String("resting".into()), Argument::Void]);
	assert_eq!(read_view(unknown), Err(Invalid::Arguments));
	assert_eq!(read_view(Argument::List(vec![Argument::Void])), Err(Invalid::Arguments));
}
