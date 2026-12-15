//! How the bot keeps each conversation's harness session and the settings
//! a member chose in it, and how it reads them back.
use super::*;
use rooms_testing::scratch::Scratch;

#[test]
fn remembering_a_session_forgets_every_other_harnesss() {
	let dir = Scratch::create("bot-sessions-one-harness");
	let store = Store::open(&dir).unwrap();
	let (first, second) = (ConversationId::new("c1"), ConversationId::new("c2"));
	let mut sessions = HarnessSessions::load(&store).unwrap();
	sessions.remember(&store, "claude", &first, "s1").unwrap();
	sessions.remember(&store, "pi", &second, "s2").unwrap();
	let again = HarnessSessions::load(&store).unwrap();
	assert_eq!(again.get("claude", &first), None);
	assert_eq!(again.get("pi", &second), Some("s2"));
}

#[test]
fn sessions_are_kept_per_harness_and_survive_a_reload() {
	let dir = Scratch::create("bot-sessions");
	let store = Store::open(&dir).unwrap();
	let conversation = ConversationId::new("c1");
	let mut sessions = HarnessSessions::load(&store).unwrap();
	sessions.remember(&store, "claude", &conversation, "s1").unwrap();
	assert_eq!(sessions.get("codex", &conversation), None);
	let mut again = HarnessSessions::load(&store).unwrap();
	assert_eq!(again.get("claude", &conversation), Some("s1"));
	again.forget(&store, "claude", &conversation).unwrap();
	assert_eq!(
		HarnessSessions::load(&store).unwrap().get("claude", &conversation),
		None
	);
}

#[test]
fn a_map_past_the_size_the_bot_reads_back_is_refused_before_any_write() {
	let dir = Scratch::create("bot-sessions-large");
	let store = Store::open(&dir).unwrap();
	let mut sessions = HarnessSessions::default();
	sessions.conversations.entry("claude".into()).or_default().insert(
		ConversationId::new("c1"),
		Saved {
			id: "s".repeat(MAX_STORE_BYTES),
			scope: None,
			chosen: Chosen::default(),
		},
	);
	let result = sessions.remember(&store, "claude", &ConversationId::new("c2"), "s");
	assert!(matches!(
		result,
		Err(Error::TooLarge { ref file, .. }) if file == FILE
	));
	assert!(!dir.join("sessions.json").exists());
}

fn chose(id: &str, value: &str) -> Chosen {
	let mut chosen = Chosen::default();
	chosen.chose(Set {
		id: id.into(),
		value: rooms_application::agents::thread::SetValue::Choice(value.into()),
	});
	chosen
}

/// What members chose in a session stays with its id: through a reload
/// and the id saved again, and gone with a new id, a forgotten session,
/// and a pruned conversation. A choice made before the id is saved waits
/// for it.
#[test]
fn chosen_settings_live_and_die_with_their_session_id() {
	let dir = Scratch::create("bot-sessions-chosen");
	let store = Store::open(&dir).unwrap();
	let conversation = ConversationId::new("c1");
	let large = chose("model", "large");
	let mut sessions = HarnessSessions::load(&store).unwrap();
	sessions.keep_chosen(&store, "pi", "s1", large.clone()).unwrap();
	sessions.remember(&store, "pi", &conversation, "s1").unwrap();
	sessions.remember(&store, "pi", &conversation, "s1").unwrap();
	let mut again = HarnessSessions::load(&store).unwrap();
	assert_eq!(
		again.chosen("pi", "s1"),
		large,
		"the choice waited for its id and survives a reload"
	);
	assert_eq!(
		again.chosen("claude", "s1"),
		Chosen::default(),
		"another harness has none"
	);

	let gone = again.keep_chosen(&store, "pi", "s1", Chosen::default()).unwrap();
	assert_eq!(
		gone,
		large.iter().cloned().map(Dropped::Choice).collect::<Vec<_>>(),
		"a forgotten choice is handed back"
	);
	again.keep_chosen(&store, "pi", "s1", large.clone()).unwrap();
	again.remember(&store, "pi", &conversation, "s2").unwrap();
	assert_eq!(again.chosen("pi", "s2"), Chosen::default(), "a new id starts with none");
	again.remember(&store, "pi", &conversation, "s1").unwrap();
	assert_eq!(
		again.chosen("pi", "s1"),
		Chosen::default(),
		"the replaced id's choices are gone"
	);

	again.keep_chosen(&store, "pi", "s1", large.clone()).unwrap();
	again.forget(&store, "pi", &conversation).unwrap();
	again.remember(&store, "pi", &conversation, "s1").unwrap();
	assert_eq!(
		again.chosen("pi", "s1"),
		Chosen::default(),
		"a forgotten session's choices are gone"
	);

	again.keep_chosen(&store, "pi", "s1", large.clone()).unwrap();
	again.forget_all(&store, std::slice::from_ref(&conversation)).unwrap();
	again.remember(&store, "pi", &conversation, "s1").unwrap();
	assert_eq!(
		again.chosen("pi", "s1"),
		Chosen::default(),
		"a pruned conversation's choices are gone"
	);
}

/// The shared session keeps its choices across a reload, and a cleared
/// session drops them, so the next session starts with none.
#[test]
fn the_shared_sessions_choices_go_when_it_is_cleared() {
	let dir = Scratch::create("bot-sessions-shared-chosen");
	let store = Store::open(&dir).unwrap();
	let large = chose("model", "large");
	let mut sessions = HarnessSessions::default().load_shared(&store, None).unwrap();
	sessions.keep_shared(&store, "pi", Some("a")).unwrap();
	sessions.keep_chosen(&store, "pi", "a", large.clone()).unwrap();
	let mut again = HarnessSessions::default().load_shared(&store, None).unwrap();
	assert_eq!(again.chosen("pi", "a"), large);
	again.keep_shared(&store, "pi", Some("a")).unwrap();
	assert_eq!(again.chosen("pi", "a"), large, "the same id keeps its choices");
	again.keep_shared(&store, "pi", None).unwrap();
	again.keep_shared(&store, "pi", Some("a")).unwrap();
	assert_eq!(again.chosen("pi", "a"), Chosen::default());
}

/// A session map past a thread's bounds, or not the bot's at all, stops
/// the bot with the file, the cause, and what to do.
#[test]
fn an_unreadable_session_map_says_why_and_what_to_do() {
	use rooms_application::agents::thread::MAX_SETTINGS;
	let dir = Scratch::create("bot-sessions-unreadable");
	let store = Store::open(&dir).unwrap();
	let sets: Vec<_> = (0..=MAX_SETTINGS)
		.map(|n| serde_json::json!({"id": format!("s{n}"), "value": "v"}))
		.collect();
	let map = serde_json::json!({"pi": {"c1": {"id": "s1", "chosen": sets}}});
	store.write_bytes(FILE, map.to_string().as_bytes()).unwrap();
	let Err(Error::Config(line)) = HarnessSessions::load(&store) else {
		panic!("a stored set past its bound is refused");
	};
	assert_eq!(
		line,
		format!(
			"sessions.json in the bot directory is unreadable: a saved session holds more than {MAX_SETTINGS} \
			 chosen settings. To keep the other sessions, remove entries from the \"chosen\" list of session s1, \
			 under the conversation key \"c1\", until it holds at most {MAX_SETTINGS} in sessions.json. To start \
			 every conversation's agent session over, move sessions.json aside as a backup and restart"
		)
	);
	store.write_bytes(FILE, b"[1]").unwrap();
	let Err(Error::Config(line)) = HarnessSessions::load(&store) else {
		panic!("another file's shape is refused");
	};
	assert!(line.starts_with("sessions.json in the bot directory is unreadable: it is not the bot's session map ("));
	assert!(line.ends_with(START_FRESH), "{line}");
}

/// A shared session whose choices are past a thread's bounds stops the bot
/// with the cause, and the remedy names the list to remove and what moving
/// the file aside costs.
#[test]
fn a_shared_session_with_a_refused_chosen_list_says_to_remove_the_list() {
	let dir = Scratch::create("bot-shared-unreadable");
	let store = Store::open(&dir).unwrap();
	let set = serde_json::json!({"id": "model", "value": "large"});
	let shared = serde_json::json!({"harness": "pi", "id": "s1", "chosen": [set, set]});
	store.write_bytes(SHARED_FILE, shared.to_string().as_bytes()).unwrap();
	let sessions = HarnessSessions::load(&store).unwrap();
	let Err(Error::Config(line)) = sessions.load_shared(&store, None) else {
		panic!("a stored set chosen twice is refused");
	};
	assert_eq!(
		line,
		"shared-session.json in the bot directory is unreadable: a saved session chooses the setting model \
		 twice. To keep the shared agent session, remove its \"chosen\" list from shared-session.json and \
		 restart. Moving shared-session.json aside as a backup instead starts the shared agent session over. \
		 Use --session-scope conversation to serve with the saved conversation sessions"
	);
}

/// Past [`MAX_UNSAVED_CHOICES`], the oldest unsaved session's choices go
/// and are named, so the bot can log them.
#[test]
fn unsaved_choices_past_their_bound_are_named_as_they_go() {
	let dir = Scratch::create("bot-sessions-unsaved");
	let store = Store::open(&dir).unwrap();
	let mut sessions = HarnessSessions::load(&store).unwrap();
	let large = chose("model", "large");
	for n in 0..MAX_UNSAVED_CHOICES {
		let dropped = sessions
			.keep_chosen(&store, "pi", &format!("s{n}"), large.clone())
			.unwrap();
		assert_eq!(dropped, []);
	}
	let dropped = sessions.keep_chosen(&store, "pi", "last", large.clone()).unwrap();
	assert_eq!(dropped, [Dropped::Unsaved("s0".into())]);
}

/// A session saved before it held choices reads back as a bare id.
#[test]
fn a_bare_session_id_reads_back() {
	let read: Read = serde_json::from_value(serde_json::json!("s1")).unwrap();
	let saved = Saved::try_from(read).unwrap();
	assert_eq!(saved.id, "s1");
	assert_eq!(serde_json::to_value(saved).unwrap(), "s1");
}

#[test]
fn the_widest_harness_at_every_kept_conversation_stays_under_the_size_it_reads_back() {
	use rooms_application::agents::thread::{MAX_NAME_BYTES, MAX_SETTINGS, SetValue};
	use rooms_application::content::session::workspace::MAX_ID_UNITS;
	let mut full = Chosen::default();
	for n in 0..MAX_SETTINGS {
		full.chose(Set {
			id: format!("{n}{}", "\"".repeat(MAX_NAME_BYTES - 1)),
			value: SetValue::Choice("\"".repeat(MAX_NAME_BYTES)),
		});
	}
	assert_eq!(full.iter().count(), MAX_SETTINGS);
	let mut sessions = HarnessSessions::default();
	let widest = crate::bot::harness::names().max_by_key(|name| name.len());
	if let Some(harness) = widest {
		let map = sessions.conversations.entry(harness.into()).or_default();
		for n in 0..crate::bot::conversations::MAX_CONVERSATIONS {
			let id = format!("{n:04}{}", "\u{1}".repeat(MAX_ID_UNITS - 4));
			map.insert(
				ConversationId::new(id.clone()),
				Saved {
					id: "\"".repeat(crate::bot::runner::MAX_SESSION_ID_BYTES),
					scope: serde_json::from_value(serde_json::json!({
						"kind": "direct", "grant": "0".repeat(64),
						"conversation": id, "target":"f".repeat(64),
					}))
					.unwrap(),
					chosen: full.clone(),
				},
			);
		}
	}
	let bytes = crate::bot::store::encode(FILE, &sessions.conversations, MAX_STORE_BYTES)
		.unwrap()
		.len();
	assert!(bytes <= MAX_STORE_BYTES, "{bytes} bytes");
}
