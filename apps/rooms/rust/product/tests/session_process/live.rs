//! A process on its own host hosts a terminal in a running session, and a
//! reader on a third host follows and operates it over TCP. The process is
//! the connection it attached over: the session refuses its access over
//! another while that one lasts, and closes what it opened as lost when it
//! ends.
use super::session_rig::{Fixture, attach, host, run_within};
use super::*;
use glowcap::{Argument, CaptpVersion, ConnectOptions, PendingWork};
use rooms_application::{
	agents::thread,
	content::session::{Preset, Terms},
	failure::FailureCode,
	live::{
		Control, Controls, Depth, Detail, Held, Share,
		followed::{Reading, Took},
		hosting::Refusal,
		kind::Kind,
		terminal::{self, Change, Size, Status, Terminal},
	},
	word::Word,
};
use rooms_glowcap::{
	client::{Client, workspace::Workspace},
	live::{self as wire, FromReader},
};
use rooms_platform::HostPlatform;
use rooms_services::session::attached::Grants;
use std::{
	cell::{Cell, RefCell},
	rc::Rc,
};

async fn until(what: &str, mut met: impl FnMut() -> bool) {
	let deadline = Instant::now() + Duration::from_secs(20);
	while !met() {
		assert!(Instant::now() < deadline, "{what}");
		tokio::time::sleep(Duration::from_millis(20)).await;
	}
}

#[test]
fn a_process_on_another_host_hosts_a_terminal_until_its_connection_ends() {
	let fixture = Fixture::start("live-hosting", &["live-one"], "live-room");
	run_within(Duration::from_secs(60), async {
		let management = std::fs::read_to_string(fixture.peers[0].state.join("management.sturdyref")).unwrap();
		let issuer = host().await;
		let grants = Grants::attach(&issuer, HostPlatform, &management).await.unwrap();
		let terms = Terms::new(Preset::Collaborator.values()).unwrap();
		let issued = grants.issue("the harness", &terms).await.unwrap();

		let process = host().await;
		let view = attach(&process, &issued.link).await;
		let calls = Rc::new(RefCell::new(Vec::new()));
		let taken = calls.clone();
		let inbox = process.host().spawn(move |verb, args| {
			assert_eq!(verb, Some(wire::CALL));
			taken.borrow_mut().push(wire::read_call(args)?);
			Ok(Argument::Void)
		});
		let hosting = view.live_hosting(&inbox.unwrap()).await.unwrap();
		let thread = thread::Thread::new("test harness".into(), None).unwrap();
		let archived = hosting.open(&thread, None).await.unwrap();
		let close = thread::Change::End(thread::Status::Closed);
		hosting.change::<thread::Thread>(archived, &close).await.unwrap();
		hosting.change::<thread::Thread>(archived, &close).await.unwrap();
		hosting.withdraw(archived).await.unwrap();
		let gone = hosting.withdraw(archived).await.unwrap_err();
		assert_eq!(gone.failure_code(), Some(FailureCode::LiveObjectGone));

		let second = host().await;
		let again = attach(&second, &issued.link).await;
		let elsewhere = second.host().spawn(|_, _| Ok(Argument::Void)).unwrap();
		let taken = again.live_hosting(&elsewhere).await.err().unwrap();
		assert!(taken.to_string().contains(&Refusal::Attached.to_string()), "{taken}");
		let operate = Word::new("operate").unwrap();
		let held = Held(4);
		let operated = Control {
			word: operate.clone(),
			reference: held,
		};
		let opened = Terminal::new("tests".into(), "cargo test".into(), Size::DEFAULT, Some(operated)).unwrap();
		let object = hosting.open(&opened, None).await.unwrap();
		let line = Change::Write(b"ok\n".to_vec());
		hosting.change::<Terminal>(object, &line).await.unwrap();
		let shown = Share {
			detail: Detail::Full,
			controls: Controls::new([operate]).unwrap(),
		};
		let (_, name) = hosting.share(object, shown, None).await.unwrap();

		let reader = host().await;
		let locator = glowcap::parse_sturdyref(&issued.link, CaptpVersion::V1_0)
			.unwrap()
			.locator;
		let connection = reader.connect(&locator, ConnectOptions::default()).await.unwrap();
		let link = connection.fetch(&name).await.unwrap();
		let read = Rc::new(RefCell::new(Reading::new(&Kind::of::<Terminal>())));
		let ended = Rc::new(Cell::new(false));
		let (reading, over) = (read.clone(), ended.clone());
		let to = reader
			.host()
			.spawn(move |verb, args| {
				let took = reading.borrow_mut().take(wire::told(verb, args))?;
				over.set(over.get() || matches!(took, Took::Ended(_)));
				Ok(Argument::Void)
			})
			.unwrap();
		let depth = Depth::Whole;
		let (verb, args) = FromReader::Follow { depth, inbox: &to }.write();
		let kind = reader.host().send(&link, verb, &args).await.unwrap();
		assert_eq!(kind.as_str(), Some(terminal::KIND));
		let revision = || read.borrow().copy().revision();
		until("the reader never held the whole terminal", || revision() == Some(1)).await;

		// The call reaches the process's inbox on its own host, and its
		// answer finds the call through the reference the process hosts by.
		let control = read.borrow().control_reference(held).cloned().unwrap();
		let stop = Word::new("stop").unwrap();
		let verb = stop.clone();
		let (said, args) = FromReader::Call { verb, body: b"now" }.write();
		let answering = async {
			until("the call never reached its process", || !calls.borrow().is_empty()).await;
			let call = calls.borrow_mut().remove(0);
			hosting.settle(call.id, Ok(b"stopped")).await.unwrap();
		};
		let (answer, ()) = tokio::join!(reader.host().send(&control, said, &args), answering);
		assert_eq!(answer.unwrap(), Argument::Bytes(b"stopped".to_vec()));

		// A call its process has not answered is refused when the process's
		// connection ends, and what the process left open closes as lost.
		let (said, args) = FromReader::Call {
			verb: stop,
			body: b"again",
		}
		.write();
		let leaving = async move {
			until("the second call never reached its process", || {
				!calls.borrow().is_empty()
			})
			.await;
			drop((hosting, view));
			process.close(PendingWork::Cancel).await.unwrap();
		};
		let (unanswered, ()) = tokio::join!(reader.host().send(&control, said, &args), leaving);
		let unanswered = unanswered.unwrap_err();
		assert!(
			unanswered.to_string().contains(&Refusal::Gone.to_string()),
			"{unanswered}"
		);
		let status = || {
			let state = read.borrow().copy().state()?;
			Some(serde_json::from_slice::<Terminal>(&state).unwrap().status())
		};
		until("the terminal was never closed as lost", || {
			status() == Some(Status::Lost)
		})
		.await;
		assert!(
			!ended.get(),
			"a reader keeps following a closed terminal while it is kept"
		);

		// The access hosts again over the connection that was refused.
		let rehosting = again.live_hosting(&elsewhere).await.unwrap();
		rehosting.open(&opened, None).await.unwrap();
		drop((rehosting, again, elsewhere));
		second.close(PendingWork::Cancel).await.unwrap();

		drop((link, control, to, connection));
		reader.close(PendingWork::Cancel).await.unwrap();
		drop(grants);
		issuer.close(PendingWork::Cancel).await.unwrap();
	});
	fixture.finish();
}

/// The next process asks for its desk while the last one still looks
/// attached there, and attaches only after the session has seen that one go.
/// The session answered the desk of the retired place, so the attach is
/// refused there and lands at the desk the access is answered now.
#[test]
fn a_process_attaches_after_the_desk_it_was_answered_retired() {
	let fixture = Fixture::start("live-retired-desk", &["live-retired"], "live-retired-room");
	run_within(Duration::from_secs(60), async {
		let management = std::fs::read_to_string(fixture.peers[0].state.join("management.sturdyref")).unwrap();
		let issuer = host().await;
		let grants = Grants::attach(&issuer, HostPlatform, &management).await.unwrap();
		let terms = Terms::new(Preset::Collaborator.values()).unwrap();
		let issued = grants.issue("the harness", &terms).await.unwrap();
		let parsed = glowcap::parse_sturdyref(&issued.link, CaptpVersion::V1_0).unwrap();
		let swiss = std::str::from_utf8(&parsed.swissnum).unwrap();

		// The first process hosts a terminal, and a reader follows it.
		let first = host().await;
		let view = attach(&first, &issued.link).await;
		let inbox = first.host().spawn(|_, _| Ok(Argument::Void)).unwrap();
		let hosting = view.live_hosting(&inbox).await.unwrap();
		let opened = Terminal::new("tests".into(), "cargo test".into(), Size::DEFAULT, None).unwrap();
		let object = hosting.open(&opened, None).await.unwrap();
		let shown = Share {
			detail: Detail::Full,
			controls: Controls::none(),
		};
		let (_, name) = hosting.share(object, shown, None).await.unwrap();
		let reader = host().await;
		let connection = reader
			.connect(&parsed.locator, ConnectOptions::default())
			.await
			.unwrap();
		let link = connection.fetch(&name).await.unwrap();
		let read = Rc::new(RefCell::new(Reading::new(&Kind::of::<Terminal>())));
		let reading = read.clone();
		let to = reader
			.host()
			.spawn(move |verb, args| {
				reading.borrow_mut().take(wire::told(verb, args))?;
				Ok(Argument::Void)
			})
			.unwrap();
		let (verb, args) = FromReader::Follow {
			depth: Depth::Whole,
			inbox: &to,
		}
		.write();
		reader.host().send(&link, verb, &args).await.unwrap();

		// The next process asks for its desk while the first is attached. An
		// attach there is refused as taken, and the first hosts on.
		let next = host().await;
		let session = next.connect(&parsed.locator, ConnectOptions::default()).await.unwrap();
		let reference = session.fetch(swiss).await.unwrap();
		let workspace = Workspace::new(Client::new(session, HostPlatform), reference);
		let desk = workspace.live_desk().await.unwrap();
		let elsewhere = next.host().spawn(|_, _| Ok(Argument::Void)).unwrap();
		let taken = workspace.live_hosting_at(desk.clone(), &elsewhere).await.err().unwrap();
		assert!(taken.to_string().contains(&Refusal::Attached.to_string()), "{taken}");
		let line = Change::Write(b"ok\n".to_vec());
		hosting.change::<Terminal>(object, &line).await.unwrap();
		until("the reader never saw the first process write", || {
			read.borrow().copy().revision() == Some(1)
		})
		.await;

		// The first process leaves, and the session closes its terminal as lost.
		drop((hosting, view));
		first.close(PendingWork::Cancel).await.unwrap();
		let status = || {
			let state = read.borrow().copy().state()?;
			Some(serde_json::from_slice::<Terminal>(&state).unwrap().status())
		};
		until("the terminal was never closed as lost", || {
			status() == Some(Status::Lost)
		})
		.await;

		// The next process attaches at the desk it was answered.
		let rehosting = workspace.live_hosting_at(desk, &elsewhere).await.unwrap();
		rehosting.open(&opened, None).await.unwrap();

		drop((rehosting, workspace, elsewhere));
		next.close(PendingWork::Cancel).await.unwrap();
		drop((link, to, connection));
		reader.close(PendingWork::Cancel).await.unwrap();
		drop(grants);
		issuer.close(PendingWork::Cancel).await.unwrap();
	});
	fixture.finish();
}
