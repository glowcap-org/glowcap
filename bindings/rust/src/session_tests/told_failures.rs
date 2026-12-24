//! A tell carries no answer, so the Host records why a told behavior failed in
//! its Context's journal, once, whoever sent the tell.
use super::ending_stream::connect_ending;
use super::support::*;
use crate::{Argument, FailureLayer, PendingWork};

/// Behaviors that fail each way a behavior can, with the record each leaves.
fn failing(host: &Host, session: &Session) -> Vec<(&'static str, Ref, Option<&'static str>)> {
	let refuses = host.spawn(|_, _| Err("it failed".into())).unwrap();
	let panics = host.spawn(|_, _| panic!("it panicked")).unwrap();
	let forwards = session.caretaker(&refuses).unwrap().proxy.clone();
	let owner = host.clone();
	let defers = host
		.spawn(move |_, _| {
			owner.defer_turn().map_err(|_| "no answer to defer".to_string())?;
			Ok(Argument::Void)
		})
		.unwrap();
	let owner = host.clone();
	// A tell gives this one no resolver, so its task has nothing to break and
	// the Host never learns that the work failed.
	let detaches = host
		.spawn(move |_, _| {
			let answer = owner.defer_turn_if_answer().map_err(|error| error.to_string())?;
			tokio::task::spawn_local(async move {
				tokio::task::yield_now().await;
				if let Some(mut answer) = answer {
					answer.break_with("it failed later").unwrap();
				}
			});
			Ok(Argument::Void)
		})
		.unwrap();
	vec![
		("refuses", refuses, Some("it failed")),
		("panics", panics, Some("it panicked")),
		("forwards", forwards, Some("it failed")),
		("defers", defers, Some("no answer to defer")),
		("detaches", detaches, None),
	]
}

#[tokio::test]
async fn a_told_behavior_that_fails_leaves_one_record() {
	LocalSet::new()
		.run_until(async {
			let (host, client) = (Host::new_host(), Host::new_host());
			let ending = connect_ending(&client, &host, "unused").await;
			for (how, actor, expected) in failing(&host, &ending.accepted) {
				let shared = actor.clone();
				host.publish(how, move || {
					Box::new(move |_, _| Ok(Argument::Reference(shared.clone())))
				})
				.unwrap();
				let door = ending.dialed.fetch(how).await.unwrap();
				let Argument::Reference(far) = ending.dialed.send(&door, "get", &[]).await.unwrap() else {
					panic!("{how} did not cross");
				};
				for via in ["Host::tell", "Session::tell", "a partner's tell"] {
					match via {
						"Host::tell" => host.tell(&actor, "note", &[]),
						"Session::tell" => ending.accepted.tell(&actor, "note", &[]),
						_ => ending.dialed.tell(&far, "note", &[]),
					}
					.unwrap();
					tokio::time::sleep(Duration::from_millis(20)).await;
					let records: Vec<_> = host
						.take_failures()
						.unwrap()
						.into_iter()
						.map(|record| {
							(
								record.operation,
								record.layer,
								record.primary_name,
								record.primary_message,
							)
						})
						.collect();
					let expected: Vec<_> = expected
						.iter()
						.map(|message| {
							(
								"tell.behavior".to_string(),
								FailureLayer::ApplicationObserver,
								"ForeignBehaviorBroke".to_string(),
								message.to_string(),
							)
						})
						.collect();
					assert_eq!(records, expected, "{how} through {via}");
				}
				// A caller that waits hears the failure, so the journal keeps nothing.
				let answer = ending.dialed.send(&far, "note", &[]).await;
				assert!(answer.is_err(), "{how}: {answer:?}");
				assert_eq!(host.take_failures().unwrap(), [], "{how} answered");
			}
			assert_eq!(client.take_failures().unwrap(), []);
			host.close(PendingWork::Cancel).await.unwrap();
			client.close(PendingWork::Cancel).await.unwrap();
		})
		.await;
}
