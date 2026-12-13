use super::*;
use crate::bot::{
	classify::ActLine,
	config::SessionScope,
	engine::{acts, calls, fixture, shown_threads},
	rooms::{ConversationId, Kind},
	runner::thread::Watch,
};
use futures_util::FutureExt;
use rooms_application::{
	agents::thread::{Change, Context, Setting, Value},
	room::act::Act,
};
use std::fs;

#[tokio::test(start_paused = true)]
async fn a_replacement_waits_for_the_exact_views_in_flight_report() {
	let value = Context { used: 1, size: 100 };
	for stalled in [false, true] {
		let mut parts = fixture::parts("standing-report-replacement");
		parts.config.session_scope = SessionScope::Bot;
		let session = parts.scratch.join("session");
		fs::write(session.join("hosting"), "").unwrap();
		let env = parts.env();
		let shown = &env.shown_threads;
		let (watch, reports) = Watch::reporting_for_test(Change::Context(value));
		let origin = crate::bot::engine::shown_threads::Origin {
			conversation: crate::bot::rooms::ConversationId::new("room"),
			kind: Kind::Room,
			direct_scope: None,
		};
		let handle = crate::bot::engine::shown_threads::show(&env, Some(watch), origin, "room", 0)
			.await
			.unwrap();
		let host = session.join(format!("hosted-{}.json", handle.object.0));
		let hosted = || serde_json::from_slice::<Thread>(&fs::read(&host).unwrap()).unwrap();
		if stalled {
			fs::write(session.join("thread-change-faults"), "stall\n").unwrap();
		}
		let following = shown.started.borrow_mut().pop().unwrap();
		let mut publish = std::pin::pin!(follow(&env, following));
		assert!(publish.as_mut().now_or_never().is_none());
		let acknowledged = (!stalled).then_some(value);
		assert_eq!(hosted().context(), acknowledged);
		assert_eq!(shown.held.borrow()[0].thread.context(), acknowledged);

		drop(reports);
		let (replacement, _reports) = Watch::reporting_for_test(Change::Context(value));
		shown.update_shared_watch(&replacement);
		assert!(shown.started.borrow().is_empty());
		if stalled {
			// The host left the first call unconfirmed while the new worker
			// reported the same value. Keep the old object's capacity reserved
			// for withdrawal instead of trusting either value on it.
			assert!(publish.as_mut().now_or_never().is_none());
			tokio::time::advance(HOSTING_DEADLINE).await;
			assert!(publish.as_mut().now_or_never().is_some());
			assert!(shown.held.borrow().is_empty());
			assert_eq!(shown.retiring.borrow()[0].view.handle, handle);
			assert_eq!(hosted().context(), None);
		} else {
			assert!(publish.as_mut().now_or_never().is_none());
			assert_eq!(hosted().context(), Some(value));
			let calls = fs::read_to_string(session.join("calls.jsonl")).unwrap();
			assert_eq!(calls.lines().filter(|row| row.contains("context")).count(), 1);
			shown.held.borrow()[0].reporting.stop();
			assert!(publish.as_mut().now_or_never().is_some());
		}
	}
}

#[tokio::test(start_paused = true)]
async fn room_setting_acts_have_one_pending_slot_for_a_shared_worker() {
	let mut parts = fixture::parts("standing-setting-admission");
	parts.config.session_scope = SessionScope::Bot;
	fs::write(parts.scratch.join("session/hosting"), "").unwrap();
	let env = parts.env();
	let conversation = ConversationId::new("room");
	let origin = shown_threads::Origin {
		conversation: conversation.clone(),
		kind: Kind::Room,
		direct_scope: None,
	};
	let (watch, _reports) = Watch::reporting_for_test(Change::Settings(vec![Setting {
		id: "thinking".into(),
		name: "Thinking".into(),
		value: Value::Toggle(false),
	}]));
	let handle = shown_threads::show(&env, Some(watch), origin, "room", 0).await.unwrap();
	let link = "ocapn://stand-in.tcp/s/turn";
	env.minted.record(link, handle);
	let following = env.shown_threads.started.borrow_mut().pop().unwrap();
	let mut publish = std::pin::pin!(follow(&env, following));
	assert!(publish.as_mut().now_or_never().is_none());

	let ask = || {
		assert!(env.acts.hear(acts::Heard {
			conversation: conversation.clone(),
			line: ActLine {
				from: None,
				scope: None,
				said: None,
				act: Act::new(link, "set", br#"{"id":"thinking","value":true}"#).unwrap(),
			},
		}));
	};
	let busy = "The agent is already handling a setting change.";
	let unavailable = "The agent could not start again.";
	let log = || fs::read_to_string(env.store.root().join("bot.log")).unwrap();

	// The view's worker has closed. The first change waits to reopen it.
	let worker = env.shared_agent.try_lock().unwrap();
	let mut dispatch = std::pin::pin!(calls::answer(&env));
	ask();
	assert!(dispatch.as_mut().now_or_never().is_none());
	for _ in 0..4 {
		ask();
		assert!(dispatch.as_mut().now_or_never().is_none());
	}
	let waiting = log();
	assert_eq!(waiting.matches(busy).count(), 4);
	assert!(!waiting.contains(unavailable));

	// No saved session exists in this fixture. That refusal releases the slot.
	drop(worker);
	assert!(dispatch.as_mut().now_or_never().is_none());
	ask();
	assert!(dispatch.as_mut().now_or_never().is_none());
	let completed = log();
	assert_eq!(completed.matches(busy).count(), 4);
	assert_eq!(completed.matches(unavailable).count(), 2);
}

#[tokio::test(start_paused = true)]
async fn command_routing_does_not_wait_for_view_publication() {
	use rooms_application::agents::thread::Command;

	let parts = fixture::parts("command-routing");
	fs::write(parts.scratch.join("session/hosting"), "").unwrap();
	let env = parts.env();
	let origin = shown_threads::Origin {
		conversation: ConversationId::new("room"),
		kind: Kind::Room,
		direct_scope: None,
	};
	let review = Command {
		name: "review".into(),
		description: "Review changes".into(),
		hint: None,
	};
	let offered = vec![review.clone()];
	let invalid = vec![review.clone(), review];
	for published in [false, true] {
		for commands in [vec![], offered.clone(), invalid.clone()] {
			let expected = if commands == invalid {
				published
			} else {
				!commands.is_empty()
			};
			let (watch, _reports) = Watch::reporting_for_test(Change::Commands(commands));
			shown_threads::show(&env, Some(watch), origin.clone(), "room", 0)
				.await
				.unwrap();
			let shown = &env.shown_threads;
			if published {
				shown.held.borrow_mut()[0]
					.thread
					.apply(Change::Commands(offered.clone()))
					.unwrap();
			}
			assert_eq!(shown.offers("room", &origin, "review"), expected);
			assert!(!shown.offers("room", &origin, "other"));
		}
	}
}
