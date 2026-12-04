//! A share named by a secret keeps one link in a running session. A later
//! share by the same secret, from the same process or from one attached after
//! it left, takes the link over: the earlier share's readers are told it was
//! replaced, and a reader who fetches the link again follows the newer object.
use super::session_rig::{Fixture, attach, host, run_within};
use super::*;
use glowcap::{Argument, CaptpVersion, ConnectOptions, PendingWork};
use rooms_application::{
	content::session::{Preset, Terms},
	live::{
		Controls, Depth, Detail, Share,
		followed::{Reading, Took},
		hosting::Refusal,
		kind::Kind,
		terminal::{self, Size, Terminal},
	},
};
use rooms_glowcap::live::{self as wire, FromReader};
use rooms_platform::HostPlatform;
use rooms_services::session::attached::Grants;
use std::{cell::RefCell, rc::Rc};

async fn until(what: &str, mut met: impl FnMut() -> bool) {
	let deadline = Instant::now() + Duration::from_secs(20);
	while !met() {
		assert!(Instant::now() < deadline, "{what}");
		tokio::time::sleep(Duration::from_millis(20)).await;
	}
}

fn terminal(title: &str) -> Terminal {
	Terminal::new(title.into(), "cargo test".into(), Size::DEFAULT, None).unwrap()
}

fn shown() -> Share {
	Share {
		detail: Detail::Full,
		controls: Controls::none(),
	}
}

#[test]
fn a_named_share_keeps_its_link_for_the_next_object_and_the_next_process() {
	let fixture = Fixture::start("live-named", &["live-named"], "live-named-room");
	run_within(Duration::from_secs(60), async {
		let management = std::fs::read_to_string(fixture.peers[0].state.join("management.sturdyref")).unwrap();
		let issuer = host().await;
		let grants = Grants::attach(&issuer, HostPlatform, &management).await.unwrap();
		let terms = Terms::new(Preset::Collaborator.values()).unwrap();
		let issued = grants.issue("the bot", &terms).await.unwrap();
		let secret = [9; wire::NAME_BYTES];

		let first = host().await;
		let view = attach(&first, &issued.link).await;
		let inbox = first.host().spawn(|_, _| Ok(Argument::Void)).unwrap();
		let hosting = view.live_hosting(&inbox).await.unwrap();
		let object = hosting.open(&terminal("first"), None).await.unwrap();
		let (_, name) = hosting.share(object, shown(), Some(&secret)).await.unwrap();
		let (_, other) = hosting
			.share(object, shown(), Some(&[8; wire::NAME_BYTES]))
			.await
			.unwrap();
		assert_ne!(name, other, "another secret names another link");

		// A reader follows the link, and the same process shares a new object
		// by the same secret: the reader is told the share was replaced.
		let reader = host().await;
		let locator = glowcap::parse_sturdyref(&issued.link, CaptpVersion::V1_0)
			.unwrap()
			.locator;
		let connection = reader.connect(&locator, ConnectOptions::default()).await.unwrap();
		let ended = Rc::new(RefCell::new(None::<String>));
		let follow = async |title: &str| {
			let link = connection.fetch(&name).await.unwrap();
			let read = Rc::new(RefCell::new(Reading::new(&Kind::of::<Terminal>())));
			let (reading, over) = (read.clone(), ended.clone());
			let to = reader
				.host()
				.spawn(move |verb, args| {
					if let Took::Ended(why) = reading.borrow_mut().take(wire::told(verb, args))? {
						*over.borrow_mut() = Some(why.to_owned());
					}
					Ok(Argument::Void)
				})
				.unwrap();
			let (verb, args) = FromReader::Follow {
				depth: Depth::Whole,
				inbox: &to,
			}
			.write();
			let kind = reader.host().send(&link, verb, &args).await.unwrap();
			assert_eq!(kind.as_str(), Some(terminal::KIND));
			let titled = || {
				let state = read.borrow().copy().state()?;
				Some(serde_json::from_slice::<Terminal>(&state).unwrap().title().to_owned())
			};
			until("the reader never held the terminal", || {
				titled().as_deref() == Some(title)
			})
			.await;
			(link, to)
		};
		let held = follow("first").await;
		let next = hosting.open(&terminal("second"), None).await.unwrap();
		let (_, again) = hosting.share(next, shown(), Some(&secret)).await.unwrap();
		assert_eq!(again, name, "one secret keeps one link");
		until("the replaced share's reader was never told", || {
			ended.borrow().is_some()
		})
		.await;
		let why = ended.borrow_mut().take().unwrap();
		assert!(why.contains(&Refusal::Replaced.to_string()), "{why}");
		let held = (held, follow("second").await);

		// Another process may not take the name while this one is attached.
		// Once it has left, the next process takes the same link.
		let second = host().await;
		let later = attach(&second, &issued.link).await;
		drop((hosting, view));
		first.close(PendingWork::Cancel).await.unwrap();
		let elsewhere = second.host().spawn(|_, _| Ok(Argument::Void)).unwrap();
		let rehosting = later.live_hosting(&elsewhere).await.unwrap();
		let third = rehosting.open(&terminal("third"), None).await.unwrap();
		let (_, taken) = rehosting.share(third, shown(), Some(&secret)).await.unwrap();
		assert_eq!(taken, name, "the next process keeps the link");
		let held = (held, follow("third").await);

		drop((rehosting, later, elsewhere));
		second.close(PendingWork::Cancel).await.unwrap();
		drop((held, connection));
		reader.close(PendingWork::Cancel).await.unwrap();
		drop(grants);
		issuer.close(PendingWork::Cancel).await.unwrap();
	});
	fixture.finish();
}
