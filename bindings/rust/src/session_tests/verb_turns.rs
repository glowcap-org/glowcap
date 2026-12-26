//! Most C verbs run whatever work is queued before they return, so any of them
//! can run a hosted behavior. The behavior's own registration names its Host,
//! so it acts the same whichever verb ran it.
use super::ending_stream::connect_ending;
use super::support::*;
use crate::{Argument, PendingWork};
use std::any::Any;
use std::future::Future;
use std::pin::Pin;

/// Start `verb`, as its first poll does, and keep the rest of it unfinished.
fn start<T: 'static>(verb: impl Future<Output = T> + 'static) -> Box<dyn Any> {
	let mut verb: Pin<Box<dyn Future<Output = T>>> = Box::pin(verb);
	let mut cx = std::task::Context::from_waker(std::task::Waker::noop());
	let _ = verb.as_mut().poll(&mut cx);
	Box::new(verb)
}

/// Call `verb` on `session`, and return what must outlive it.
fn call(verb: &str, session: &Rc<Session>, far: Ref) -> Box<dyn Any> {
	let (host, own) = (session.host(), Rc::clone(session));
	let locator = crate::Locator::bare(crate::abi_constants::TRANSPORT_TCP, "127.0.0.1:9017");
	let budget = Some(Duration::from_secs(5));
	match verb {
		"Session::fetch" => start(async move { own.fetch("far").await }),
		"Session::send" => Box::new(session.send(&far, "note", &[])),
		"Session::tell" => Box::new(session.tell(&far, "note", &[])),
		"Session::listen" => Box::new(session.listen(&far)),
		"Session::resolve" => start(async move { own.resolve(&far).await }),
		"Session::enliven" => start(async move { own.enliven("ocapn://refused").await }),
		"Session::break_far_promises" => Box::new(session.break_far_promises("over")),
		"Session::close" => start(async move { own.close(PendingWork::Finish { grace: None }).await }),
		"Session::accept_over" => start(async move {
			let (_partner, stream) = tokio::io::duplex(1 << 16);
			Session::accept_over(&host, "tcp", "127.0.0.1:9016", "127.0.0.1:9016", stream, budget).await
		}),
		"Session::dial_over" => start(async move {
			let (_partner, stream) = tokio::io::duplex(1 << 16);
			Session::dial_over(&host, &locator, stream, budget).await
		}),
		"Host::send" => Box::new(host.send(&far, "note", &[])),
		"Host::tell" => Box::new(host.tell(&far, "note", &[])),
		"Ref::drop" => {
			drop(far);
			Box::new(())
		}
		_ => unreachable!("{verb}"),
	}
}

#[tokio::test]
async fn a_behavior_acts_for_its_host_whichever_verb_runs_it() {
	LocalSet::new()
		.run_until(async {
			for verb in [
				"Session::fetch",
				"Session::send",
				"Session::tell",
				"Session::listen",
				"Session::resolve",
				"Session::enliven",
				"Session::break_far_promises",
				"Session::close",
				"Session::accept_over",
				"Session::dial_over",
				"Host::send",
				"Host::tell",
				"Ref::drop",
			] {
				let (host, client) = (Host::new_host(), Host::new_host());
				client.publish("far", || Box::new(|_, _| Ok(Argument::Void))).unwrap();
				let ending = connect_ending(&client, &host, "unused").await;
				let accepted = Rc::new(ending.accepted);
				let far = accepted.fetch("far").await.unwrap();
				let heard = Rc::new(Cell::new(0));
				let hearing = Rc::clone(&heard);
				let inbox = host
					.spawn(move |_, _| {
						hearing.set(hearing.get() + 1);
						Ok(Argument::Void)
					})
					.unwrap();
				let ran = Rc::new(Cell::new(false));
				let (relaying, teller) = (Rc::clone(&ran), host.clone());
				let relay = host
					.spawn(move |_, _| {
						relaying.set(true);
						teller.tell(&inbox, "note", &[]).map_err(|error| error.to_string())?;
						let mut answer = teller.defer_turn().map_err(|error| error.to_string())?;
						tokio::task::spawn_local(async move {
							tokio::task::yield_now().await;
							answer.fulfill(&"relayed".into()).unwrap();
						});
						Ok(Argument::Void)
					})
					.unwrap();
				let relayed = host.send(&relay, "go", &[]);
				let early = ran.get();
				let kept = call(verb, &accepted, far);
				if let Some(told) = kept.downcast_ref::<crate::Result<()>>() {
					assert!(told.is_ok(), "{verb}: {told:?}");
				}
				// A close steps on its own task, and a drop queues its release.
				let waits = ["Session::close", "Ref::drop"].contains(&verb);
				assert_eq!((early, ran.get()), (false, !waits), "{verb}");
				let answer = tokio::time::timeout(Duration::from_secs(5), relayed)
					.await
					.unwrap_or_else(|_| panic!("no answer under {verb}"));
				assert_eq!(answer.unwrap(), "relayed".into(), "{verb}");
				assert_eq!(heard.get(), 1, "the tell under {verb}");
				drop(kept);
				host.close(PendingWork::Cancel).await.unwrap();
				client.close(PendingWork::Cancel).await.unwrap();
			}
		})
		.await;
}
