//! Exercise exact view ownership and admission when a route changes.
use super::*;

#[cfg(feature = "test-support")]
fn direct_origin(dm: &str, generation: u64) -> Origin {
	let scope = serde_json::from_value(serde_json::json!({
		"kind": "direct", "conversation": dm,
		"grant": "8".repeat(64), "target": "9".repeat(64),
		"direct_inbox": format!("{:016x}{generation:016x}", 12_u64),
	}))
	.unwrap();
	Origin {
		conversation: ConversationId::new(dm),
		kind: Kind::Direct,
		direct_scope: Some(scope),
	}
}

#[cfg(feature = "test-support")]
#[tokio::test]
async fn a_standing_dm_settings_link_survives_turn_link_rollover_until_its_route_retires() {
	use crate::bot::{classify::ActLine, config::SessionScope, engine::acts, store::data_stem};
	use rooms_application::{live::hosting::ObjectId, room::act::Act};

	let mut parts = crate::bot::engine::fixture::parts("shared-dm-view-ownership");
	parts.config.session_scope = SessionScope::Bot;
	std::fs::write(parts.scratch.join("session/hosting"), "").unwrap();
	let env = parts.env();
	let original = direct_origin("dm", 1);
	let replacement = direct_origin("dm", 2);
	let stem = data_stem(&original.conversation, original.direct_scope.as_ref());
	assert_eq!(
		stem,
		data_stem(&replacement.conversation, replacement.direct_scope.as_ref())
	);
	let watch = Watch::closed_for_test();

	shared_view(&env, watch.clone(), &original, &stem, None);
	let mut openings = ready(&env, 0, 0);
	assert_eq!(openings.len(), 1, "one initial view");
	show(&env, openings.pop().unwrap()).await;
	let (old_handle, old_link) = {
		let held = env.shown_threads.held.borrow();
		(held[0].handle, held[0].direct_watch.as_ref().unwrap().link().to_owned())
	};
	let setting_target = |origin: &Origin, link: &str| {
		acts::call(
			&env,
			&acts::Heard {
				conversation: origin.conversation.clone(),
				line: ActLine {
					from: None,
					scope: origin.direct_scope.clone(),
					said: None,
					act: Act::new(link, "set", br#"{"id":"thinking","value":true}"#).unwrap(),
				},
			},
		)
		.map(|called| called.handle)
	};
	let old_turn_link = "ocapn://stand-in.tcp/s/old-turn";
	env.minted.record(old_turn_link, old_handle);
	assert_eq!(setting_target(&original, old_turn_link), Ok(old_handle));
	let other_handle = Handle {
		object: ObjectId(u64::MAX),
		..old_handle
	};
	for turn in 0..acts::MAX_MINTED {
		env.minted
			.record(&format!("ocapn://stand-in.tcp/s/other-turn-{turn}"), other_handle);
	}
	assert_eq!(setting_target(&original, old_turn_link), Err(acts::Why::RetiredThread));
	assert_eq!(setting_target(&original, &old_link), Ok(old_handle));

	shared_view(&env, watch, &replacement, &stem, None);
	assert!(
		ready(&env, 0, 0).is_empty(),
		"the old view cannot take the replacement route"
	);
	{
		let mut held = env.shown_threads.held.borrow_mut();
		assert!(held[0].route.origin == original);
		// The next workspace inspection confirms this exact callback departed.
		held.retain(|one| one.route.origin != original);
	}
	let mut openings = ready(&env, 0, 0);
	assert_eq!(openings.len(), 1, "one replacement view");
	show(&env, openings.pop().unwrap()).await;

	let held = env.shown_threads.held.borrow();
	assert!(held[0].route.origin == replacement);
	assert_ne!(held[0].handle, old_handle);
	let new_handle = held[0].handle;
	let new_link = held[0].direct_watch.as_ref().unwrap().link().to_owned();
	drop(held);
	assert_ne!(new_link, old_link);
	assert_eq!(setting_target(&replacement, &old_link), Err(acts::Why::RetiredThread));
	assert_eq!(setting_target(&original, &new_link), Err(acts::Why::NoThread));
	assert_eq!(setting_target(&replacement, &new_link), Ok(new_handle));
}

#[test]
fn departure_fences_the_opening_and_leaves_newer_work_for_the_same_place() {
	let mut shared = Shared::default();
	let origin = Origin {
		conversation: ConversationId::new("dm"),
		kind: Kind::Direct,
		direct_scope: None,
	};
	for admitted in [1, 3] {
		shared.waiting.push_back(View {
			origin: origin.clone(),
			admitted,
			stem: "dm".into(),
			turn: None,
		});
	}
	shared.active.insert(
		"dm".into(),
		Opening {
			origin,
			admitted: 0,
			turn: None,
			retired: false,
		},
	);

	shared.retire_departed(|_, admitted| admitted < 2);
	assert!(shared.active.get("dm").unwrap().retired);
	assert_eq!(shared.waiting.len(), 1);
	assert_eq!(shared.waiting.front().unwrap().admitted, 3);
}

#[test]
fn a_stalled_conversations_newest_card_leaves_room_for_an_unrelated_view() {
	let mut shared = Shared::default();
	let room = "busy-room";
	shared.active.insert(
		room.into(),
		Opening {
			origin: Origin {
				conversation: ConversationId::new(room),
				kind: Kind::Room,
				direct_scope: None,
			},
			admitted: 0,
			turn: None,
			retired: false,
		},
	);
	for at in 0..MAX_OPEN {
		shared.waiting.push_back(View {
			origin: Origin {
				conversation: ConversationId::new(format!("waiting-{at}")),
				kind: Kind::Room,
				direct_scope: None,
			},
			admitted: 0,
			stem: room.into(),
			turn: None,
		});
	}

	assert!(!admit_view(&[], &mut shared, room));
	assert!(admit_view(&[], &mut shared, "ready-room"));
	assert_eq!(shared.waiting.len(), MAX_OPEN - 1);
	assert_eq!(
		shared.waiting.front().unwrap().origin.conversation.as_str(),
		"waiting-0"
	);
	assert_eq!(
		shared.waiting.back().unwrap().origin.conversation.as_str(),
		format!("waiting-{}", MAX_OPEN - 2)
	);
}

#[cfg(feature = "test-support")]
#[tokio::test]
async fn a_full_host_reclaims_one_idle_offer_and_waits_for_its_retirement() {
	let mut parts = crate::bot::engine::fixture::parts("dm-offer-capacity");
	parts.config.session_scope = crate::bot::config::SessionScope::Bot;
	std::fs::write(parts.scratch.join("session/hosting"), "").unwrap();
	let env = parts.env();
	let shown = &env.shown_threads;
	let offer = |n: usize| View {
		origin: direct_origin(&format!("dm{n}"), n as u64 + 1),
		stem: format!("s{n}"),
		admitted: 1,
		turn: None,
	};
	for n in 0..view_budget::MAX_STANDING {
		shown.shared.borrow_mut().offers.push_back(offer(n));
		show(&env, ready(&env, 0, 0).pop().unwrap()).await;
	}
	// A shared worker can be busy without reserving every conversation.
	let _opening =
		crate::bot::runner::thread::Threads::opening(&env.threads, crate::bot::harness_sessions::SHARED_STEM);
	let handle = shown.held.borrow()[0].handle;
	let request = crate::bot::rooms::Called {
		handle,
		call: rooms_application::live::hosting::Call {
			id: rooms_application::live::hosting::CallId(0),
			share: rooms_application::live::hosting::ShareId(0),
			object: handle.object,
			control: super::super::SET,
			verb: rooms_application::word::Word::new(rooms_application::agents::thread::SET).unwrap(),
			body: br#"{"prepare":true}"#.to_vec(),
		},
	};
	let setting = shown.take(&request, "unknown").unwrap().unwrap();
	shown.shared.borrow_mut().offers.extend([offer(100), offer(101)]);
	assert!(ready(&env, 0, 0).is_empty());
	assert_eq!(shown.retiring.borrow()[0].view.route.stem, "s1");
	drop(setting);
	assert!(ready(&env, 0, 0).is_empty());
	let retired = shown.retiring.borrow_mut().pop().unwrap();
	assert!(retire(&env, retired.view.handle, retired.disposition, Some(&retired.view)).await);
	let mut jobs = ready(&env, 0, 0);
	assert_eq!(jobs.len(), 1);
	assert!(matches!(&jobs[0], Job::Offer(view) if view.stem == "s100"));
	show(&env, jobs.pop().unwrap()).await;
	assert_eq!(shown.held.borrow().len(), view_budget::MAX_STANDING);
	assert!(shown.retiring.borrow().is_empty());
	let held = shown.held.borrow();
	assert_eq!(held[0].handle, handle);
	assert!(matches!(
		view_budget::space(&env, &held, &shown.shared.borrow(), 0),
		view_budget::Space::Replace(0)
	));
}
