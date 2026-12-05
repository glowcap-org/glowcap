//! A view calls a control of a live object its session follows. The call
//! reaches the process that hosts the object as the view wrote it, and the
//! view is answered the outcome that process gave. A hold takes a call only
//! when an access that may interact asked for one that does.
use super::{
	live_following::{at, command, reads},
	live_hosting::{Stage, until},
	*,
};
use rooms_application::{
	content::permissions::Permission,
	failure::FailureCode,
	live::{
		Control, Controls, Detail, Held, Share,
		following::Refusal,
		hosting::{self, Call, CallId, MAX_CALL_BYTES, MAX_CALL_MS},
		terminal::{Change, Size, Status, Terminal},
	},
	word::Word,
};
use rooms_glowcap::{
	client::workspace::{Hosting, Workspace},
	live as wire,
};
use std::cell::{Cell, RefCell};
use tokio::sync::watch;

/// Have the process settle the call it is sent with `outcome`.
async fn settles(
	desk: &Hosting<Platform>,
	calls: &RefCell<Vec<Call>>,
	outcome: std::result::Result<&[u8], &str>,
) -> Call {
	until(|| !calls.borrow().is_empty()).await;
	let call = calls.borrow_mut().remove(0);
	desk.settle(call.id, outcome).await.unwrap();
	call
}

#[tokio::test]
async fn a_view_calls_a_control_and_is_answered_what_its_process_gave() {
	run().await;
}
pub(super) async fn run() {
	tokio::task::LocalSet::new()
		.run_until(async {
			environment::within(20_000, async {
				let hosting = Stage::open("live-calling-host", 161, "127.0.0.1:9011").await;
				let reading = Stage::open("live-calling-reader", 162, "127.0.0.1:9012").await;
				let (host, reader) = (&hosting.host, &reading.owner);

				// A process hosts a command and shares it with its control.
				let calls = Rc::new(RefCell::new(Vec::<Call>::new()));
				let taken = calls.clone();
				let process = host
					.spawn(move |_, args| {
						taken.borrow_mut().push(wire::read_call(args)?);
						Ok(Argument::Void)
					})
					.unwrap();
				let (source, control) = hosting.owner.derive(hosting.terms(), 1, Stage::powers()).await.unwrap();
				let desk = Workspace::local(host.clone(), hosting.platform.clone(), source.clone());
				let desk = desk.live_hosting(&process).await.unwrap();
				let operate = Word::new("operate").unwrap();
				let held = Held(4);
				let operated = Control {
					word: operate.clone(),
					reference: held,
				};
				let ran = Terminal::new("tests".into(), "cargo test".into(), Size::DEFAULT, Some(operated)).unwrap();
				let ran = desk.open(&ran, None).await.unwrap();
				let shown = Share {
					detail: Detail::Full,
					controls: Controls::new([operate]).unwrap(),
				};
				let (_, name) = desk.share(ran, shown, None).await.unwrap();
				let wanted = command(&hosting.link(&name));
				let (dialed, accepted) =
					results::connect(&reading.host, host, &hosting.locator, gate::Gate::default()).await;

				// A page that may interact holds the command and calls its
				// control. The process takes the call as the page wrote it, and
				// the page is answered what the process settled it with.
				let (seen, access) = reader.derive(reading.terms(), 1, Stage::powers()).await.unwrap();
				let page = Workspace::local(reading.host.clone(), Platform::default(), seen.clone());
				let hold = page.live_calling(&wanted).await.unwrap();
				let stamp = reads(&hold, |read| at(read) == Some(0)).await.current.unwrap();
				let stop = || Word::new("stop").unwrap();
				let stopped = settles(&desk, &calls, Ok(b"stopped"));
				let (answer, call) = tokio::join!(hold.call(stamp, held, stop(), b"now"), stopped);
				assert_eq!(answer.unwrap(), b"stopped");
				assert_eq!(
					(call.control, call.verb.as_str(), call.body.as_slice()),
					(held, "stop", &b"now"[..])
				);
				let running = settles(&desk, &calls, Err("not while it runs"));
				let (refused, _) = tokio::join!(hold.call(stamp, held, stop(), b"now"), running);
				let refused = refused.unwrap_err().to_string();
				let coded = FailureCode::LiveControlRefused.line("not while it runs");
				assert!(refused.contains(&coded), "{refused}");

				// A call of a number the copy does not name, and one that
				// carries too much, are refused before anything is sent.
				let unnamed = hold.call(stamp, Held(5), stop(), b"").await.unwrap_err().to_string();
				assert!(unnamed.contains(&Refusal::Control.to_string()), "{unnamed}");
				let heavy = vec![0; MAX_CALL_BYTES + 1];
				let heavy = hold.call(stamp, held, stop(), &heavy).await.unwrap_err().to_string();
				assert!(heavy.contains(&hosting::Refusal::Size.to_string()), "{heavy}");

				// A hold that only reads takes no call, and an access that may
				// only observe is answered no hold that does.
				let watching = page.live_following(&wanted).await.unwrap();
				reads(&watching, |read| at(read) == Some(0)).await;
				assert!(watching.call(stamp, held, stop(), b"now").await.is_err());
				let observing = [Permission::ObserveWorkspace.key()];
				let observing = reading.policy.value_for_kind(session::KIND, &observing, &[]).unwrap();
				let (onlooker, _) = reader.derive(observing, 0, ControlPowers::default()).await.unwrap();
				let onlooker = Workspace::local(reading.host.clone(), Platform::default(), onlooker);
				assert!(onlooker.live_calling(&wanted).await.is_err());
				let looking = onlooker.live_following(&wanted).await.unwrap();
				reads(&looking, |read| at(read) == Some(0)).await;
				assert!(looking.call(stamp, held, stop(), b"now").await.is_err());
				environment::yield_turn().await;
				assert!(calls.borrow().is_empty(), "a refused call reached the process");
				watching.release().await.unwrap();
				looking.release().await.unwrap();

				// A process that settles nothing leaves the view answered that
				// its host did not answer, well inside a request's time.
				let clock = watch::Sender::new(0_u64);
				*reading.platform.clock_ms.borrow_mut() = Some(clock.clone());
				let answered = Cell::new(false);
				let waits = async {
					let slow = hold.call(stamp, held, stop(), b"now").await;
					answered.set(true);
					slow
				};
				let passes = async {
					until(|| !calls.borrow().is_empty()).await;
					while !answered.get() {
						clock.send_modify(|now| *now += 1_000);
						environment::yield_turn().await;
					}
				};
				let (slow, ()) = tokio::join!(waits, passes);
				let slow = slow.unwrap_err().to_string();
				assert!(slow.contains("did not answer in time"), "{slow}");
				reading.platform.clock_ms.borrow_mut().take();
				let late = calls.borrow_mut().remove(0);
				desk.settle(late.id, Ok(b"")).await.unwrap();

				// A call the process never settles is refused to its caller once
				// its bound passes, while the session applies what else arrives.
				let unsettled = hosting::Refusal::Unsettled.to_string();
				let ahead = &hosting.platform.ahead_ms;
				let busy = async {
					until(|| !calls.borrow().is_empty()).await;
					ahead.set(ahead.get() + MAX_CALL_MS);
					let unknown = desk.settle(CallId(u64::MAX), Ok(b"")).await.unwrap_err();
					assert!(
						unknown.to_string().contains(&hosting::Refusal::Call.to_string()),
						"{unknown}"
					);
				};
				let soon = environment::within(MAX_CALL_MS / 3, hold.call(stamp, held, stop(), b"now"));
				let (refused, ()) = tokio::join!(soon, busy);
				let refused = refused.expect("refused before its timer").unwrap_err().to_string();
				assert!(refused.contains(&unsettled), "{refused}");
				calls.borrow_mut().clear();
				// And so it is while the session rests, when its timer fires.
				let resting = async {
					until(|| !calls.borrow().is_empty()).await;
					ahead.set(ahead.get() + MAX_CALL_MS);
					hosting.platform.only.set(Some("live::expiry::Due"));
					hosting.platform.expired.set(true);
				};
				let (refused, ()) = tokio::join!(hold.call(stamp, held, stop(), b"now"), resting);
				hosting.platform.expired.set(false);
				hosting.platform.only.set(None);
				let refused = refused.unwrap_err().to_string();
				assert!(refused.contains(&unsettled), "{refused}");
				calls.borrow_mut().clear();

				// Revoking a number and issuing it again does not retarget a
				// control selected from the old display.
				desk.change::<Terminal>(ran, &Change::Control(None)).await.unwrap();
				reads(&hold, |read| at(read) == Some(1)).await;
				let restored = Control {
					word: Word::new("operate").unwrap(),
					reference: held,
				};
				desk.change::<Terminal>(ran, &Change::Control(Some(restored)))
					.await
					.unwrap();
				let fresh = reads(&hold, |read| at(read) == Some(2)).await.current.unwrap();
				assert_ne!(stamp, fresh);
				let stale = hold.call(stamp, held, stop(), b"now").await.unwrap_err().to_string();
				assert!(stale.contains(&Refusal::Control.to_string()), "{stale}");
				let (called, _) = tokio::join!(
					hold.call(fresh, held, stop(), b"now"),
					settles(&desk, &calls, Ok(b"done"))
				);
				assert_eq!(called.unwrap(), b"done");

				// The command ends and its control goes with it.
				let ended = Change::End(Status::Exited(0));
				desk.change::<Terminal>(ran, &ended).await.unwrap();
				reads(&hold, |read| at(read) == Some(3)).await;
				let over = hold.call(fresh, held, stop(), b"now").await.unwrap_err().to_string();
				assert!(over.contains(&Refusal::Control.to_string()), "{over}");
				hold.release().await.unwrap();

				reader.close().await.unwrap();
				drop((hold, watching, looking, page, onlooker, seen, access));
				drop((desk, process, source, control));
				dialed.close(PendingWork::Cancel).await.unwrap();
				accepted.close(PendingWork::Cancel).await.unwrap();
				reading.close().await;
				hosting.owner.close().await.unwrap();
				hosting.close().await;
			})
			.await
			.expect("live calling proof deadline");
		})
		.await;
}
