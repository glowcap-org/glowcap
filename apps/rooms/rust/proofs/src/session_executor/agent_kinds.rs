//! The managed session hosts and follows the application agent kinds.
use super::{
	live_following::reads,
	live_hosting::{Stage, until},
	*,
};
use rooms_application::{
	agents::{
		bot::Bot,
		thread::{SET, Set, SetValue, Thread},
	},
	live::{Control, Controls, Detail, Held, Live, Share, following::Wanted, hosting::Call},
	word::Word,
};
use rooms_glowcap::{client::workspace::Workspace, live as wire};
use std::cell::RefCell;

#[tokio::test]
async fn agent_kinds_open_and_follow_over_the_managed_session() {
	tokio::task::LocalSet::new()
		.run_until(async {
			environment::within(10_000, async {
				let hosting = Stage::open("agent-kind-host", 163, "127.0.0.1:9011").await;
				let reading = Stage::open("agent-kind-reader", 164, "127.0.0.1:9012").await;
				let (source, _) = hosting.owner.derive(hosting.terms(), 1, Stage::powers()).await.unwrap();
				let (watcher, _) = reading.owner.derive(reading.terms(), 1, Stage::powers()).await.unwrap();
				let calls = Rc::new(RefCell::new(Vec::<Call>::new()));
				let taking = calls.clone();
				let inbox = hosting
					.host
					.spawn(move |verb, args| {
						assert_eq!(verb, Some(wire::CALL));
						taking.borrow_mut().push(wire::read_call(args)?);
						Ok(Argument::Void)
					})
					.unwrap();
				let producer = Workspace::local(hosting.host.clone(), hosting.platform.clone(), source);
				let desk = producer.live_hosting(&inbox).await.unwrap();
				let consumer = Workspace::local(reading.host.clone(), reading.platform.clone(), watcher);
				let (dialed, accepted) =
					results::connect(&reading.host, &hosting.host, &hosting.locator, gate::Gate::default()).await;

				let bot = Bot::new("helper".into()).unwrap();
				let hosted = desk.open(&bot, None).await.unwrap();
				let (_, name) = desk
					.share(
						hosted,
						Share {
							detail: Detail::Full,
							controls: Controls::new([]).unwrap(),
						},
						None,
					)
					.await
					.unwrap();
				let view = consumer
					.live_following(&Wanted::new(Bot::KIND, &hosting.link(&name), "whole").unwrap())
					.await
					.unwrap();
				let copy = reads(&view, |view| view.copy.is_some()).await.copy.unwrap();
				assert_eq!(serde_json::from_slice::<Bot>(&copy.state).unwrap(), bot);
				view.release().await.unwrap();

				let control = Held(3);
				let set = Word::new(SET).unwrap();
				let thread = Thread::new(
					"fixture".into(),
					Some(Control {
						word: set.clone(),
						reference: control,
					}),
				)
				.unwrap();
				let hosted = desk.open(&thread, None).await.unwrap();
				let (_, name) = desk
					.share(
						hosted,
						Share {
							detail: Detail::Full,
							controls: Controls::new([set.clone()]).unwrap(),
						},
						None,
					)
					.await
					.unwrap();
				let view = consumer
					.live_calling(&Wanted::new(Thread::KIND, &hosting.link(&name), "whole").unwrap())
					.await
					.unwrap();
				let read = reads(&view, |view| view.current.is_some()).await;
				assert_eq!(
					serde_json::from_slice::<Thread>(&read.copy.unwrap().state).unwrap(),
					thread
				);
				let setting = Set {
					id: "fixture".into(),
					value: SetValue::Toggle(true),
				};
				let request = serde_json::to_vec(&setting).unwrap();
				let answering = async {
					until(|| !calls.borrow().is_empty()).await;
					let call = calls.borrow_mut().remove(0);
					assert_eq!((call.object, call.control, call.verb), (hosted, control, set.clone()));
					assert_eq!(serde_json::from_slice::<Set>(&call.body).unwrap(), setting);
					desk.settle(call.id, Ok(b"accepted")).await.unwrap();
				};
				let (answer, ()) = tokio::join!(
					view.call(read.current.unwrap(), control, set.clone(), &request),
					answering
				);
				assert_eq!(answer.unwrap(), b"accepted");
				view.release().await.unwrap();

				drop((view, consumer, desk, producer, inbox));
				reading.owner.close().await.unwrap();
				hosting.owner.close().await.unwrap();
				dialed.close(PendingWork::Cancel).await.unwrap();
				accepted.close(PendingWork::Cancel).await.unwrap();
				reading.close().await;
				hosting.close().await;
			})
			.await
			.expect("agent kinds proof deadline");
		})
		.await;
}
