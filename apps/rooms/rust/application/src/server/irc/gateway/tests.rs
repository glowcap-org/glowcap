use super::*;

fn choice(name: &str) -> NetworkChoice {
	NetworkChoice {
		network: name.into(),
		host: "127.0.0.1".into(),
		port: 6667,
		tls: false,
		nick: "feed".into(),
		realname: "bridge bot; admin: alice".into(),
		sasl: None,
	}
}

#[test]
fn networks_are_retained_once_and_bridges_stand_beneath_them() {
	let mut gateway: Gateway<u32, u8> = Gateway::default();
	assert!(gateway.open_network(choice("Libera")).unwrap());
	assert!(!gateway.open_network(choice("libera")).unwrap());
	assert_eq!(gateway.network("LIBERA").unwrap().choice.network, "Libera");
	assert!(gateway.network("oftc").is_none());
	let mut other = choice("libera");
	other.port = 6697;
	assert!(gateway.open_network(other).is_err());
	assert!(gateway.join_bridge("nowhere", "#a", "p", &|_, _| false).is_err());
	let name = gateway.join_bridge("libera", "#news", "p1", &|_, _| false).unwrap();
	assert_eq!(name, "Libera/#news");
	assert!(gateway.join_bridge("libera", "#NEWS", "p2", &|_, _| false).is_err());
	assert!(gateway.join_bridge("libera", "#taken", "p3", &|_, _| true).is_err());
	let key = channel_key("libera", "#news");
	assert!(gateway.listed().next().is_none(), "a bridge lists once it stands");
	gateway.started(&key);
	assert!(
		matches!(gateway.network("libera").unwrap().status, FeedStatus::Connecting),
		"a committed first channel must expose pending connection work before the socket worker runs"
	);
	assert_eq!(gateway.listed().count(), 1);
	assert!(gateway.holds_name("libera/#NEWS"));
	assert_eq!(gateway.intent(&key).unwrap().publication_id, "p1");
	let keys = gateway.close_network("libera").unwrap();
	assert_eq!(keys.as_slice(), core::slice::from_ref(&key));
	assert!(gateway.part_bridge(&key).is_some());
	assert!(gateway.close_network("libera").is_err());
}

#[test]
fn room_labels_reserve_pending_names_without_irc_punctuation_aliases() {
	let mut gateway: Gateway<u32, u8> = Gateway::default();
	gateway.open_network(choice("Libera")).unwrap();
	gateway.join_bridge("libera", "#[room]", "p1", &|_, _| false).unwrap();
	assert!(gateway.holds_name("LIBERA/#[ROOM]"));
	assert!(gateway.by_room_name("Libera/#[room]").is_none());
	assert!(!gateway.holds_name("Libera/#{room}"));
	assert!(gateway.join_bridge("libera", "#{room}", "p2", &|_, _| false).is_err());
	let key = channel_key("libera", "#[room]");
	gateway.started(&key);
	assert!(gateway.by_room_name("LIBERA/#[ROOM]").is_some());
	assert!(gateway.by_room_name("Libera/#{room}").is_none());
	gateway.part_bridge(&key);
	assert!(!gateway.holds_name("Libera/#[room]"));
}

#[test]
fn a_member_holds_one_identity_across_a_networks_channels() {
	let mut gateway: Gateway<u32, u8> = Gateway::default();
	gateway.open_network(choice("net")).unwrap();
	gateway.join_bridge("net", "#one", "p1", &|_, _| false).unwrap();
	gateway.join_bridge("net", "#two", "p2", &|_, _| false).unwrap();
	let (one, two) = (channel_key("net", "#one"), channel_key("net", "#two"));
	for key in [&one, &two] {
		gateway
			.subscribe_reader(key, 7, "web alice", 0, crate::room::policy::MembershipKind::Participant)
			.unwrap();
	}
	gateway
		.subscribe_reader(&one, 99, "observer", 0, crate::room::policy::MembershipKind::Observer)
		.unwrap();
	assert!(gateway.seat_reader(&one, 99, "observer", 99, None).is_none());
	assert!(gateway.identity(99, "net").is_none());
	assert_eq!(gateway.seat_reader(&one, 7, "web alice", 7, None), Some(true));
	assert_eq!(gateway.seat(&one, 7).unwrap().phase, Phase::Connecting);
	assert!(gateway.seat_reader(&one, 7, "web alice", 7, None).is_none());
	assert_eq!(gateway.seat_reader(&two, 7, "web alice", 8, None), Some(true));
	let identity = gateway.identity(7, "net").unwrap();
	assert_eq!(identity.incarnation, 7);
	assert!(identity.irc_nick.starts_with("rooms-"));
	assert_eq!(identity.seats.len(), 2);
	let changed = gateway.show_identity(7, "net", Phase::Linked, Some("alice"));
	assert_eq!(changed.len(), 2);
	assert_eq!(gateway.view(&one, 7).unwrap().nick, "alice");
	assert!(gateway.seat_nick(&one, "ALICE"));
	assert_eq!(gateway.retire_seat(&one, 7), Some(false));
	assert_eq!(gateway.retire_seat(&two, 7), Some(true));
	assert!(gateway.identity(7, "net").is_none());
	assert_eq!(gateway.seat_reader(&two, 7, "web alice", 77, None), Some(true));
	assert_eq!(gateway.identity(7, "net").unwrap().incarnation, 77);
	gateway.retire_seat(&two, 7);
	gateway.identity_mut(7, "net");
	for at in 0..MAX_READERS_PER_CHANNEL as u32 {
		let nick = alloc::format!("n{at}");
		gateway
			.subscribe_reader(
				&one,
				at + 10,
				&nick,
				0,
				crate::room::policy::MembershipKind::Participant,
			)
			.unwrap();
		gateway.seat_reader(&one, at + 10, &nick, u64::from(at + 10), None);
		gateway.show_seat(&one, at + 10, Phase::Linked, None);
	}
	assert!(gateway.speaker_fits(&one, 99).is_err());
}

#[test]
fn a_chosen_identity_returns_only_with_the_proved_member_and_the_same_network() {
	let mut gateway: Gateway<u32, u8> = Gateway::default();
	let stand = |gateway: &mut Gateway<u32, u8>| {
		gateway.open_network(choice("net")).unwrap();
		gateway.join_bridge("net", "#one", "p1", &|_, _| false).unwrap();
	};
	let one = channel_key("net", "#one");
	let arrive = |gateway: &mut Gateway<u32, u8>, connection: u32, member: Option<&str>| {
		let nick = alloc::format!("alice{connection}");
		let kind = crate::room::policy::MembershipKind::Participant;
		gateway.subscribe_reader(&one, connection, &nick, 0, kind).unwrap();
		gateway.seat_reader(&one, connection, &nick, u64::from(connection), member);
		gateway.identity(connection, "net").unwrap().clone()
	};
	stand(&mut gateway);
	arrive(&mut gateway, 1, Some("key"));
	let held = gateway.identity_mut(1, "net").unwrap();
	held.irc_nick = "chosen".into();
	held.sasl = Some(SaslPlain {
		account: "alice".into(),
		password: "secret".into(),
	});
	gateway.keep_identity(1, "net", "key");
	gateway.retire_seat(&one, 1);
	let returned = arrive(&mut gateway, 2, Some("key"));
	assert_eq!(returned.irc_nick, "chosen");
	assert_eq!(returned.live_nick, "chosen");
	assert!(returned.sasl.is_some() && returned.enabled);
	for (connection, stranger) in [(3, Some("other")), (4, None)] {
		let new = arrive(&mut gateway, connection, stranger);
		assert_eq!(new.irc_nick, alloc::format!("alice{connection}"));
		assert!(new.sasl.is_none());
	}
	// A member who disconnected stays off IRC when they return.
	gateway.identity_mut(2, "net").unwrap().enabled = false;
	gateway.keep_identity(2, "net", "key");
	gateway.retire_seat(&one, 2);
	assert!(!arrive(&mut gateway, 5, Some("key")).enabled);
	assert_eq!(gateway.seat(&one, 5).unwrap().phase, Phase::Rooms);
	// The same network name opened again may be another host.
	gateway.close_network("net").unwrap();
	gateway.part_bridge(&one);
	stand(&mut gateway);
	assert_eq!(arrive(&mut gateway, 6, Some("key")).irc_nick, "alice6");
	// Leaving the last room on the network ends the choice.
	gateway.keep_identity(6, "net", "key");
	gateway.left(6, "net", "key");
	assert!(gateway.kept.get("key", "net").is_some(), "still seated there");
	gateway.retire_seat(&one, 6);
	gateway.left(6, "net", "key");
	assert!(gateway.kept.get("key", "net").is_none());
}

#[test]
fn the_oldest_kept_choice_makes_room_for_a_new_one() {
	let mut kept = Kept::default();
	let choice = Choice {
		irc_nick: "nick".into(),
		enabled: true,
		sasl: None,
	};
	for at in 0..=kept::MAX_KEPT {
		kept.put(&alloc::format!("m{at}"), "net", choice.clone());
	}
	assert!(kept.get("m0", "net").is_none());
	assert!(kept.get("m1", "NET").is_some());
}
