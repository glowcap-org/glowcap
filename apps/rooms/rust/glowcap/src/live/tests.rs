//! Each value a session, a process, and a reader say reads back as it was
//! written, and a malformed one is refused.
use super::*;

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
	assert_eq!(read_outcome(outcome(b"done")), Ok(b"done".to_vec()));
	assert_eq!(read_outcome(Argument::Void), Err(Invalid::Arguments));
}
