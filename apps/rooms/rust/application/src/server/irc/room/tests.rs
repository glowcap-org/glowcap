use super::*;
use crate::{room::carries::Carries, server::irc::protocol::parse_line};

fn line(text: &str) -> Message {
	parse_line(text).unwrap()
}
fn said(text: &str) -> Asked<'_> {
	Asked { text, operation: None }
}
fn room() -> Room<u32, &'static str> {
	Room::new("fixture", "#news", "gwbot", "pub-1", "127.0.0.1:1").unwrap()
}
fn no_view(_: u32) -> Option<View> {
	None
}
fn no_seat(_: &str) -> bool {
	false
}
fn tells<'a>(effects: &'a Effects<u32, &'static str>, connection: u32) -> Vec<&'a Notice> {
	effects
		.tells
		.iter()
		.filter(|(c, _, _)| *c == connection)
		.map(|(_, _, n)| n)
		.collect()
}

#[test]
fn replacing_a_reader_preserves_feed_demand_and_releases_its_old_inbox() {
	let mut room = room();
	room.subscribe(1, "reader", "old", MembershipKind::Participant, "note", 400, &no_view)
		.unwrap();
	room.relay().connected();
	room.observe(&line(":gwbot!u@h JOIN :#news"), &no_seat, &no_view)
		.unwrap();
	let effects = room
		.subscribe(1, "renamed", "new", MembershipKind::Observer, "note", 400, &no_view)
		.unwrap();
	assert!(effects.relay.is_empty(), "replacement emitted a feed PART/JOIN");
	assert_eq!(effects.releases, [(1, "old")]);
	assert_eq!(effects.presence, [1]);
	assert_eq!(room.membership_kind(1).unwrap(), MembershipKind::Observer);
	assert!(
		tells(&effects, 1)
			.iter()
			.any(|notice| matches!(notice, Notice::Leave { nick, .. } if nick == "reader"))
	);
	assert!(room.prepare_post(1, said("read only")).is_err());
}

#[test]
fn the_room_is_built_on_ircs_terms() {
	assert!(Room::<u32, u8>::new("bad name", "#c", "n", "p", "o").is_err());
	assert!(Room::<u32, u8>::new("net", "chan", "n", "p", "o").is_err());
	assert!(Room::<u32, u8>::new("net", "#a b", "n", "p", "o").is_err());
	for channel in [
		"#a\0b",
		"#bell\u{7}",
		"#clear\u{1b}[2J",
		"#flip\u{202e}",
		"#mark\u{61c}",
	] {
		assert_eq!(
			Room::<u32, u8>::new("net", channel, "n", "p", "o").err(),
			Some(Invalid::Channel),
			"{channel:?}"
		);
	}
	let room = room();
	assert_eq!(room.name(), "fixture/#news");
	assert_eq!(room.info().kind, PublicationKind::Bridge);
	assert!(room.line_bytes() > 300);
}

#[test]
fn exhausted_line_identity_refuses_before_a_post_is_admitted() {
	let mut room = room();
	room.subscribe(1, "reader", "inbox", MembershipKind::Participant, "", 400, &no_view)
		.unwrap();
	room.next_line = 1_u64 << 53;
	let refused = room.prepare_post(1, said("never admitted")).unwrap_err();
	assert_eq!(refused.reason(), "IRC bridge line identifiers exhausted");
}

#[test]
fn a_reader_is_seated_told_the_room_and_hears_the_channel() {
	let mut room = room();
	let refused = room
		.subscribe(
			1,
			"irc/fake",
			"inbox",
			MembershipKind::Participant,
			"note",
			400,
			&no_view,
		)
		.unwrap_err();
	assert!(refused.detail.contains("reserved"));
	let effects = room
		.subscribe(1, "reader", "inbox", MembershipKind::Participant, "note", 400, &no_view)
		.unwrap();
	let heard = tells(&effects, 1);
	assert!(matches!(heard[0], Notice::Join { .. }));
	assert_eq!(heard[1], &Notice::Watching(0));
	// IRC keeps no link previews and relays no typing, and a client returns
	// from joining on the roster, so this arrives before it.
	assert_eq!(heard[2], &Notice::Carries(Carries::NOTHING));
	assert_eq!(heard[3], &Notice::Policy(crate::room::policy::RoomPolicy::Open));
	assert!(matches!(heard[4], Notice::LineBytes { bytes: 400, .. }));
	assert!(matches!(heard[5], Notice::Bridge { .. }));
	assert!(matches!(heard[6], Notice::Roster { .. }));
	assert!(effects.count_changed);
	// The feed joins, and the channel's names arrive as irc/ members.
	room.relay().connected();
	room.observe(&line(":gwbot!u@h JOIN :#news"), &no_seat, &no_view)
		.unwrap();
	room.observe(
		&line(":s 353 gwbot = #news :gwbot @alice reader"),
		&|nick| nick == "reader",
		&no_view,
	)
	.unwrap();
	let effects = room
		.observe(&line(":s 366 gwbot #news :end"), &no_seat, &no_view)
		.unwrap();
	let Notice::Roster { names, .. } = &tells(&effects, 1)[0] else {
		panic!("no roster");
	};
	assert_eq!(names, &["irc/alice", "reader"]);
	let effects = room
		.observe(
			&line(":alice!u@h PRIVMSG #news :\u{1}ACTION dances\u{1}"),
			&no_seat,
			&no_view,
		)
		.unwrap();
	assert!(
		matches!(&tells(&effects, 1)[0], Notice::Line { from, text, line: id, .. } if from == "irc/alice" && text == "/me dances" && id.get() == 1)
	);
	let effects = room
		.observe(&line(":alice!u@h TOPIC #news :ship day"), &no_seat, &no_view)
		.unwrap();
	assert!(
		matches!(&tells(&effects, 1)[0], Notice::Subject { subject, changed: true } if subject.description() == "ship day")
	);
	// A topic the room cannot hold as a subject is said as a plain line.
	let effects = room
		.observe(
			&line(":alice!u@h TOPIC #news :ocapn://peer.tcp/s/x the board"),
			&no_seat,
			&no_view,
		)
		.unwrap();
	assert!(
		matches!(&tells(&effects, 1)[0], Notice::Announcement(said) if said.ends_with("ocapn://peer.tcp/s/x the board"))
	);
	let effects = room.observe(&line(":alice!u@h NICK :al"), &no_seat, &no_view).unwrap();
	let rename = tells(&effects, 1);
	assert!(matches!(rename.as_slice(), [
		Notice::Leave { said, nick: before },
		Notice::Join { said: silent, nick: after },
	] if said == "irc/alice is now irc/al" && before == "irc/alice" && silent.is_empty() && after == "irc/al"));
	// The seated member's own echo is not a second arrival.
	let effects = room
		.observe(
			&line(":reader!u@h PRIVMSG #news :hi"),
			&|nick| nick == "reader",
			&no_view,
		)
		.unwrap();
	assert!(effects.tells.is_empty());
	let effects = room.observe(&line(":al!u@h QUIT :bye"), &no_seat, &no_view).unwrap();
	assert!(matches!(&tells(&effects, 1)[0], Notice::Leave { nick, .. } if nick == "irc/al"));
	let post = room.prepare_post(1, said("hello")).unwrap();
	assert_eq!(post.from, "reader");
	let effects = room.commit_post(&post);
	assert!(
		matches!(&tells(&effects, 1)[0], Notice::Line { from, text, line: id, .. } if from == "reader" && text == "hello" && id.get() == 2)
	);
	assert!(room.prepare_post(2, said("x")).is_err());
	let effects = room.away(1, "lunch").unwrap();
	assert!(matches!(&tells(&effects, 1)[0], Notice::Away { why, .. } if why == "lunch"));
	let effects = room.retire(1, Some("parted"));
	assert!(matches!(tells(&effects, 1)[0], Notice::Ended(_)));
	assert_eq!(effects.releases, [(1, "inbox")]);
	assert!(room.membership_kind(1).is_err());
}

#[test]
fn what_is_said_and_what_the_channel_does_leave_every_seat_as_it_was() {
	let mut room = room();
	room.subscribe(1, "reader", "inbox", MembershipKind::Participant, "note", 400, &no_view)
		.unwrap();
	let heard = room
		.observe(&line(":ada!u@h PRIVMSG #news :hello"), &no_seat, &no_view)
		.unwrap();
	assert_eq!(tells(&heard, 1).len(), 1);
	assert!(!heard.inventory_changed);
	assert!(!room.note_to(1, "seat news").inventory_changed);
	assert!(!room.away(1, "lunch").unwrap().inventory_changed);
	let post = room.prepare_post(1, said("hello back")).unwrap();
	assert!(!room.commit_post(&post).inventory_changed);
	let seated = |nick: &str| nick == "reader";
	for heard in [
		":reader!u@h PRIVMSG #news :hello back",
		":ada!u@h PRIVMSG #other :elsewhere",
		":bob!u@h JOIN #news",
		":ada!u@h PART #news",
	] {
		assert!(
			!room.observe(&line(heard), &seated, &no_view).unwrap().inventory_changed,
			"{heard}"
		);
	}
	assert!(room.leave(1).inventory_changed);
}

#[test]
fn a_disconnect_clears_the_irc_roster_once() {
	let mut room = room();
	room.subscribe(1, "reader", "inbox", MembershipKind::Participant, "", 1, &no_view)
		.unwrap();
	room.relay().connected();
	room.observe(&line(":gwbot!u@h JOIN :#news"), &no_seat, &no_view)
		.unwrap();
	room.observe(&line(":alice!u@h JOIN :#news"), &no_seat, &no_view)
		.unwrap();
	let effects = room.disconnected(&no_view);
	assert!(
		matches!(&tells(&effects, 1)[0], Notice::Roster { said, names } if said == "the IRC connection ended" && names == &["reader"])
	);
	assert!(room.disconnected(&no_view).tells.is_empty());
}

#[test]
fn the_channels_subject_reaches_every_arrival_and_clears_when_the_channel_has_none() {
	let subject = |notice: &&Notice| match notice {
		Notice::Subject { subject, .. } => Some(String::from(subject.description())),
		_ => None,
	};
	let mut room = room();
	room.subscribe(1, "reader", "one", MembershipKind::Participant, "note", 400, &no_view)
		.unwrap();
	room.relay().connected();
	room.observe(&line(":gwbot!u@h JOIN :#news"), &no_seat, &no_view)
		.unwrap();
	let effects = room
		.observe(&line(":s 332 gwbot #news :ship day"), &no_seat, &no_view)
		.unwrap();
	assert_eq!(
		tells(&effects, 1).iter().filter_map(subject).collect::<Vec<_>>(),
		["ship day"]
	);
	let effects = room
		.observe(&line(":s 366 gwbot #news :end"), &no_seat, &no_view)
		.unwrap();
	assert!(tells(&effects, 1).iter().all(|notice| subject(notice).is_none()));
	// A later arrival hears the subject the channel already has.
	let effects = room
		.subscribe(2, "late", "two", MembershipKind::Participant, "note", 400, &no_view)
		.unwrap();
	assert_eq!(
		tells(&effects, 2).iter().filter_map(subject).collect::<Vec<_>>(),
		["ship day"]
	);
	// The same topic again says nothing.
	let effects = room
		.observe(&line(":alice!u@h TOPIC #news :ship day"), &no_seat, &no_view)
		.unwrap();
	assert!(tells(&effects, 1).is_empty());
	// Rejoined, the channel says no topic before its names end: it has none.
	room.disconnected(&no_view);
	room.relay().connected();
	room.observe(&line(":gwbot!u@h JOIN :#news"), &no_seat, &no_view)
		.unwrap();
	let effects = room
		.observe(&line(":s 366 gwbot #news :end"), &no_seat, &no_view)
		.unwrap();
	assert_eq!(tells(&effects, 2).iter().filter_map(subject).collect::<Vec<_>>(), [""]);
	// A topic the room cannot hold takes the one before it down.
	room.observe(&line(":alice!u@h TOPIC #news :seeds"), &no_seat, &no_view)
		.unwrap();
	let effects = room
		.observe(
			&line(":alice!u@h TOPIC #news :ocapn://peer.tcp/s/x board"),
			&no_seat,
			&no_view,
		)
		.unwrap();
	let told = tells(&effects, 1);
	assert!(matches!(told[0], Notice::Announcement(_)));
	assert_eq!(told.iter().filter_map(subject).collect::<Vec<_>>(), [""]);
	// A rejoin that says the same refused topic again repeats nothing.
	room.disconnected(&no_view);
	room.relay().connected();
	room.observe(&line(":gwbot!u@h JOIN :#news"), &no_seat, &no_view)
		.unwrap();
	let effects = room
		.observe(
			&line(":s 332 gwbot #news :ocapn://peer.tcp/s/x board"),
			&no_seat,
			&no_view,
		)
		.unwrap();
	assert!(tells(&effects, 1).is_empty());
	// IRC formatting stays in a subject, as it does in a line.
	let effects = room
		.observe(&line(":alice!u@h TOPIC #news :\u{2}ship\u{2} day"), &no_seat, &no_view)
		.unwrap();
	assert_eq!(
		tells(&effects, 1).iter().filter_map(subject).collect::<Vec<_>>(),
		["\u{2}ship\u{2} day"]
	);
}

#[test]
fn an_observer_cannot_say_it_is_away_in_a_bridge_room() {
	let mut room = room();
	room.subscribe(1, "watcher", "inbox", MembershipKind::Observer, "", 1, &no_view)
		.unwrap();
	room.subscribe(2, "reader", "other", MembershipKind::Participant, "", 1, &no_view)
		.unwrap();
	for why in ["back at five", ""] {
		let refused = room.away(1, why).unwrap_err();
		assert_eq!(refused.code, Some(FailureCode::ReadOnlyMembership), "{why:?}");
	}
	assert_eq!(
		room.prepare_post(1, said("hi")).unwrap_err().code,
		Some(FailureCode::ReadOnlyMembership)
	);
	let effects = room.away(2, "lunch").unwrap();
	assert!(matches!(&tells(&effects, 1)[0], Notice::Away { why, .. } if why == "lunch"));
}

#[test]
fn a_reader_with_no_name_hears_the_channel_and_is_only_counted() {
	let mut room = room();
	room.subscribe(1, "reader", "inbox", MembershipKind::Participant, "", 400, &no_view)
		.unwrap();
	let effects = room
		.subscribe(2, "", "other", MembershipKind::Participant, "", 400, &no_view)
		.unwrap();
	for connection in [1, 2] {
		assert!(tells(&effects, connection).contains(&&Notice::Watching(1)));
	}
	assert!(
		tells(&effects, 2)
			.iter()
			.any(|notice| matches!(notice, Notice::Roster { names, .. } if names == &["reader"]))
	);
	assert_eq!(room.speaker(2).unwrap_err().code, Some(FailureCode::NickNeeded));
	assert_eq!(
		room.prepare_post(2, said("hi")).unwrap_err().code,
		Some(FailureCode::NickNeeded)
	);
	// A name puts the watcher on the list, and giving it back takes them off.
	let effects = room
		.subscribe(2, "bob", "other", MembershipKind::Participant, "", 400, &no_view)
		.unwrap();
	assert!(tells(&effects, 1).contains(&&Notice::Watching(0)));
	assert!(room.speaker(2).is_ok());
	let effects = room
		.subscribe(2, "", "other", MembershipKind::Participant, "", 400, &no_view)
		.unwrap();
	assert!(
		tells(&effects, 1)
			.iter()
			.any(|notice| matches!(notice, Notice::Leave { nick, .. } if nick == "bob"))
	);
	assert!(tells(&effects, 1).contains(&&Notice::Watching(1)));
}

#[test]
fn a_bridge_room_codes_a_refused_name_as_the_directory_does() {
	let mut room = room();
	for (nick, code) in [
		("room", FailureCode::NickNotAllowed),
		("Eve\u{202e}", FailureCode::NickNotAllowed),
		(&*"n".repeat(crate::room::inbox::MAX_NICK + 1), FailureCode::NickTooLong),
	] {
		assert_eq!(room.admit_reader(1, nick).unwrap_err().code, Some(code), "{nick:?}");
	}
	room.subscribe(2, "ada", "inbox", MembershipKind::Participant, "", 400, &no_view)
		.unwrap();
	for (nick, code) in [
		("ada", FailureCode::NickTaken),
		("irc/ada", FailureCode::NickNotAllowed),
	] {
		assert_eq!(room.admit_reader(1, nick).unwrap_err().code, Some(code), "{nick:?}");
	}
}

#[test]
fn a_named_post_speaks_to_the_channel_once_and_names_its_line_to_its_poster_alone() {
	let operation = "0123456789abcdef0123456789abcdef";
	let named = |text| Asked {
		text,
		operation: Some(operation),
	};
	let mut room = room();
	for (connection, nick) in [(1, "ada"), (2, "bob")] {
		room.subscribe(
			connection,
			nick,
			"inbox",
			MembershipKind::Participant,
			"note",
			400,
			&no_view,
		)
		.unwrap();
	}
	let failed = room.prepare_post(1, named("hello")).unwrap();
	assert!(room.repeated(1, named("hello")).is_err(), "it may already be there");
	room.abandon_post(failed.line);
	assert!(room.repeated(1, named("hello")).unwrap().is_none());
	let post = room.prepare_post(1, named("hello")).unwrap();
	let effects = room.commit_post(&post);
	let answers = |effects: &Effects<u32, &'static str>, connection| {
		tells(effects, connection)
			.into_iter()
			.map(|notice| match notice {
				Notice::Line { operation, line, .. } => (operation.clone(), line.get()),
				other => panic!("{other:?}"),
			})
			.collect::<Vec<_>>()
	};
	let own = answers(&effects, 1);
	assert_eq!(own[0].0.as_deref(), Some(operation));
	assert_eq!(answers(&effects, 2), [(None, own[0].1)]);
	// Other people's posts never push a name out, and nobody else holds it.
	for at in 0..200 {
		let operation = format!("{at:032x}");
		let other = Asked {
			text: "more",
			operation: Some(&operation),
		};
		room.prepare_post(2, other).unwrap();
	}
	assert!(room.repeated(2, named("hello")).unwrap().is_none());
	// It is found again from another connection under the same nick.
	room.retire(1, None);
	room.subscribe(1, "ada", "inbox", MembershipKind::Participant, "note", 400, &no_view)
		.unwrap();
	let again = room.repeated(1, named("hello")).unwrap().unwrap();
	assert_eq!(answers(&again, 1), own);
	assert!(answers(&again, 2).is_empty());
	assert!(room.repeated(1, named("other words")).is_err());
	// A name the channel may have heard outlasts the poster's settled ones.
	fn ask(operation: &str) -> Asked<'_> {
		Asked {
			text: "again",
			operation: Some(operation),
		}
	}
	let uncertain = "f".repeat(32);
	room.prepare_post(1, ask(&uncertain)).unwrap();
	for at in 0..200 {
		let operation = format!("{at:032x}");
		let post = room.prepare_post(1, ask(&operation)).unwrap();
		room.commit_post(&post);
	}
	assert!(room.repeated(1, ask(&uncertain)).is_err());
}

#[test]
fn a_name_rooms_cannot_list_never_ends_the_feed() {
	let mut room = room();
	room.subscribe(1, "reader", "inbox", MembershipKind::Participant, "", 400, &no_view)
		.unwrap();
	room.relay().connected();
	let mut hear = |text: &str| {
		let effects = room.observe(&line(text), &no_seat, &no_view).unwrap();
		tells(&effects, 1).into_iter().cloned().collect::<Vec<_>>()
	};
	hear(":gwbot!u@h JOIN :#news");
	let long = "x".repeat(MAX_NICK);
	assert!(matches!(
		&hear(&format!(":{long}!u@h JOIN #news"))[..],
		[Notice::Announcement(_)]
	));
	assert!(hear(&format!(":{long}2!u@h JOIN #news")).is_empty(), "it is said once");
	assert_eq!(
		hear(&format!(":{long}!u@h PRIVMSG #news :hello")),
		[Notice::Announcement(format!("irc/{long}: hello"))]
	);
	hear(":ada!u@h JOIN #news");
	assert!(matches!(&hear(&format!(":ada!u@h NICK {long}"))[..], [Notice::Leave { nick, .. }] if nick == "irc/ada"));
	for at in 0..=super::ROSTER_LIMIT {
		hear(&format!(":s 353 gwbot = #news :n{at}"));
	}
	let refreshed = hear(":s 366 gwbot #news :end");
	assert!(matches!(&refreshed[0], Notice::Roster { names, .. } if names.len() == super::ROSTER_LIMIT + 1));
}

#[test]
fn a_line_irc_would_cut_short_is_refused_before_anyone_hears_it() {
	let mut room = room();
	room.subscribe(1, "reader", "inbox", MembershipKind::Participant, "", 400, &no_view)
		.unwrap();
	let most = usize::try_from(room.line_bytes()).unwrap();
	assert!(room.prepare_post(1, said(&"x".repeat(most))).is_ok());
	assert!(room.prepare_post(1, said(&"x".repeat(most + 1))).is_err());
	for broken in ["first\nsecond", "first\r\nsecond"] {
		let refused = room.prepare_post(1, said(broken)).unwrap_err();
		assert!(refused.detail.contains("line breaks"), "{}", refused.detail);
	}
}
