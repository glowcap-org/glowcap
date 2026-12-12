use super::*;
use crate::bot::{config::SessionScope, engine::fixture, rooms::Kind, runner::thread::Watch};
use futures_util::FutureExt;
use rooms_application::agents::thread::{Change, Context};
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
