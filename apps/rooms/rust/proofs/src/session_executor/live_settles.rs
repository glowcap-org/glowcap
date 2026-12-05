//! Every follower a share admits settles its send at once, and the process
//! that hosts the object still changes it: what a session queues for itself
//! takes no room a process or a reader asks in. Waits on one share lifetime
//! take room only from that lifetime.
use super::{
	live_hosting::{Stage, answered, follow, until, within_turns},
	*,
};
use futures_util::FutureExt;
use rooms_application::live::{
	Controls, Depth, Detail, Share,
	hosting::{MAX_CONNECTION_FOLLOWS, MAX_SHARE_FOLLOWS, Refusal},
	terminal::{Change, Size, Terminal},
};
use rooms_glowcap::client::workspace::Workspace;
use std::{cell::RefCell, pin::pin};

#[cfg(all(test, not(target_arch = "wasm32")))]
#[tokio::test]
async fn a_process_changes_its_object_while_every_follower_settles() {
	run().await;
}
pub(super) async fn run() {
	tokio::task::LocalSet::new()
		.run_until(async {
			environment::within(20_000, async {
				let stage = Stage::open("live-settles", 145, "127.0.0.1:9011").await;
				let (host, platform, locator) = (stage.host.clone(), stage.platform.clone(), stage.locator.clone());
				let (source, control) = stage.owner.derive(stage.terms(), 1, Stage::powers()).await.unwrap();
				let process = host.spawn(|_, _| Ok(Argument::Void)).unwrap();
				let workspace = Workspace::local(host.clone(), platform.clone(), source.clone());
				let hosting = workspace.live_hosting(&process).await.unwrap();
				let opened = Terminal::new("tests".into(), "cargo test".into(), Size::DEFAULT, None).unwrap();
				let object = hosting.open(&opened, None).await.unwrap();
				let watched = Share {
					detail: Detail::Outline,
					controls: Controls::new([]).unwrap(),
				};
				let (shared, name) = hosting.share(object, watched.clone(), None).await.unwrap();

				// Readers follow as often as the share admits, each connection
				// as often as it may, and hold every send they are given
				// unanswered.
				let held = Rc::new(RefCell::new(Vec::new()));
				let mut crowds = Vec::new();
				for seed in (146..).take(MAX_SHARE_FOLLOWS / MAX_CONNECTION_FOLLOWS) {
					let crowd = Host::from_seed([seed; 32]).unwrap();
					let (came, met) = results::connect(&crowd, &host, &locator, gate::Gate::default()).await;
					let link = crowd.enliven(&stage.link(&name)).await.unwrap();
					let (holding, deferring) = (held.clone(), crowd.clone());
					let inbox = crowd
						.spawn(move |_, _| {
							let answer = deferring.defer_turn_if_answer().map_err(|error| error.to_string())?;
							holding.borrow_mut().extend(answer);
							Ok(Argument::Void)
						})
						.unwrap();
					for _ in 0..MAX_CONNECTION_FOLLOWS {
						follow(&crowd, &link, Depth::Brief, &inbox).await.unwrap();
					}
					crowds.push((crowd, came, met, link, inbox));
				}
				until(|| held.borrow().len() == MAX_SHARE_FOLLOWS).await;
				for _ in 0..16 {
					environment::yield_turn().await;
				}

				// The session applies nothing while its tasks are held, so
				// every settle it hears waits in its queue together.
				platform.suspended.set(true);
				for mut answer in held.borrow_mut().drain(..) {
					answer.fulfill(&Argument::Void).unwrap();
				}
				// A verb the link does not know is refused before it is
				// queued, and is answered after every settle on its connection.
				for (crowd, _, _, link, _) in &crowds {
					assert!(crowd.send(link, "unheard", &[]).await.is_err());
				}
				for _ in 0..16 {
					environment::yield_turn().await;
				}

				// The process's change waits its turn behind them and is never
				// refused for room. Whatever answers before the session applies
				// again is a refusal.
				{
					let more = Change::Write(b"more\n".to_vec());
					let mut changed = pin!(hosting.change::<Terminal>(object, &more));
					if let Some(refused) = within_turns(&mut changed).await {
						panic!("a change was answered while the session applied nothing: {refused:?}");
					}
					platform.suspended.set(false);
					changed.await.unwrap();
				}

				// One lifetime's waits as many as it may queue leave room for
				// another lifetime's. A lifetime no longer its share's current
				// one is answered at once, as ended.
				let (other, _) = hosting.share(object, watched, None).await.unwrap();
				let one = hosting.share_lifetime(shared).await.unwrap();
				let two = hosting.share_lifetime(other).await.unwrap();
				let ended = rooms_application::room::threads::LIFETIME_ENDED;
				platform.suspended.set(true);
				let mut waits: Vec<_> = (0..256)
					.map(|_| Box::pin(host.send(&one, ended, &[]).into_future()))
					.collect();
				let mut last = Box::pin(host.send(&one, ended, &[]).into_future());
				let refused = answered(&mut last).await.unwrap_err().to_string();
				assert!(refused.contains(&Refusal::Full.to_string()), "{refused}");
				let queued = waits
					.iter_mut()
					.map(|wait| wait.now_or_never())
					.filter(Option::is_none)
					.count();
				assert!(
					(1..256).contains(&queued),
					"{queued} of 256 waits on one lifetime queued"
				);
				let mut another = pin!(host.send(&two, ended, &[]).into_future());
				if let Some(answer) = within_turns(&mut another).await {
					panic!("a wait on another lifetime was answered: {answer:?}");
				}
				platform.suspended.set(false);
				let replaced = hosting.share_lifetime(shared).await.unwrap();
				platform.suspended.set(true);
				answered(host.send(&one, ended, &[])).await.unwrap();
				platform.suspended.set(false);
				drop((waits, replaced, one, two));

				drop((hosting, workspace, process, source, control));
				for (crowd, came, met, link, inbox) in crowds {
					drop((link, inbox));
					came.close(PendingWork::Cancel).await.unwrap();
					met.close(PendingWork::Cancel).await.unwrap();
					crowd.close(PendingWork::Cancel).await.unwrap();
				}
				stage.owner.close().await.unwrap();
				stage.close().await;
			})
			.await
			.expect("live settles proof deadline");
		})
		.await;
}
