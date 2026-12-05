//! Every follower a share admits settles its send at once, and the process
//! that hosts the object still changes it: what a session queues for itself
//! takes no room a process or a reader asks in.
use super::{
	live_hosting::{Stage, follow, until},
	*,
};
use rooms_application::live::{
	Controls, Depth, Detail, Share,
	hosting::MAX_SHARE_FOLLOWS,
	terminal::{Change, Size, Terminal},
};
use rooms_glowcap::client::workspace::Workspace;
use std::cell::RefCell;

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
				let (_, name) = hosting.share(object, watched, None).await.unwrap();

				// One reader follows as often as the share admits and holds
				// every send it is given unanswered.
				let crowd = Host::from_seed([146; 32]).unwrap();
				let (came, met) = results::connect(&crowd, &host, &locator, gate::Gate::default()).await;
				let link = crowd.enliven(&stage.link(&name)).await.unwrap();
				let held = Rc::new(RefCell::new(Vec::new()));
				let (holding, deferring) = (held.clone(), crowd.clone());
				let inbox = crowd
					.spawn(move |_, _| {
						let answer = deferring.defer_turn_if_answer().map_err(|error| error.to_string())?;
						holding.borrow_mut().extend(answer);
						Ok(Argument::Void)
					})
					.unwrap();
				for _ in 0..MAX_SHARE_FOLLOWS {
					follow(&crowd, &link, Depth::Brief, &inbox).await.unwrap();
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
				assert!(crowd.send(&link, "unheard", &[]).await.is_err());
				for _ in 0..16 {
					environment::yield_turn().await;
				}

				// The process's change waits its turn behind them and is never
				// refused for room. Whatever answers before the session applies
				// again is a refusal.
				{
					let more = Change::Write(b"more\n".to_vec());
					let changed = hosting.change::<Terminal>(object, &more);
					tokio::pin!(changed);
					let mut early = None;
					for _ in 0..200 {
						tokio::select! { biased;
							outcome = &mut changed => { early = Some(outcome); break; }
							() = environment::yield_turn() => {}
						}
					}
					if let Some(refused) = early {
						panic!("a change was answered while the session applied nothing: {refused:?}");
					}
					platform.suspended.set(false);
					changed.await.unwrap();
				}

				drop((hosting, workspace, process, inbox, link, source, control));
				came.close(PendingWork::Cancel).await.unwrap();
				met.close(PendingWork::Cancel).await.unwrap();
				crowd.close(PendingWork::Cancel).await.unwrap();
				stage.owner.close().await.unwrap();
				stage.close().await;
			})
			.await
			.expect("live settles proof deadline");
		})
		.await;
}
