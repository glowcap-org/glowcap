//! Direct receiver effects and exact client calls over actual TCP capabilities.
use super::HostPlatform;
use glowcap::{Argument, ConnectOptions, PendingWork, Ref, Runtime, RuntimeConfig, Session, tcp};
use rooms_application::{
	archive::ShareKind,
	direct::Notice,
	directory::registration::Id,
	open_graph::Selection,
	room::{
		attachment::Attachment,
		carries::Carried,
		line::{LineChange, Posted, Proposal},
		links::{LineLink, LineLinks},
		message::{ChangeKind, LineId},
	},
};
use rooms_glowcap::client::{
	Client,
	direct::{self, Direct, received_line},
};
use std::{cell::RefCell, rc::Rc, time::Duration};

/// A caller and the peer it dialed over TCP, with the peer serving.
struct Pair {
	server: tcp::Server,
	runtime: Runtime,
	peer: Rc<Session>,
	serving: tokio::task::JoinHandle<glowcap::Result<()>>,
	client: Client<HostPlatform>,
}
impl Pair {
	async fn open() -> Self {
		let server = tcp::listen("127.0.0.1", 0, Default::default()).await.unwrap();
		let runtime = Runtime::open(RuntimeConfig::providers([tcp::provider(tcp::Config {
			profiles: tcp::Profiles::TCP,
			..Default::default()
		})]))
		.await
		.unwrap();
		let locator = server.locator().unwrap();
		let (caller, peer) = tokio::join!(runtime.connect(&locator, ConnectOptions::default()), server.accept());
		let peer = Rc::new(peer.unwrap());
		let service = peer.clone();
		let serving = tokio::task::spawn_local(async move { service.serve().await });
		let client = Client::new(caller.unwrap(), HostPlatform);
		Self {
			server,
			runtime,
			peer,
			serving,
			client,
		}
	}
	/// The caller's direct conversation with the receiver the peer published.
	async fn direct(&self) -> (Ref, Direct<HostPlatform>) {
		let target = self.client.session().fetch("direct").await.unwrap();
		let id = Id::parse("11111111-1111-4111-8111-111111111111").unwrap();
		(target.clone(), Direct::adopt(self.client.clone(), target, id))
	}
	/// Close both ends once the test has dropped what it held of them.
	async fn close(self, root: Ref) {
		drop(self.client);
		self.peer.release(&root).unwrap();
		self.peer.close(PendingWork::Cancel).await.unwrap();
		self.runtime.close(PendingWork::Cancel).await.unwrap();
		self.server.close().await.unwrap();
		self.server.host().close(PendingWork::Cancel).await.unwrap();
		self.serving.await.unwrap().unwrap();
	}
}

#[tokio::test]
async fn direct_sibling_calls_and_deferred_effects_observe_the_receiver() {
	rooms_testing::local_set::run_within(Duration::from_secs(10), scenario()).await;
}
async fn scenario() {
	let pair = Pair::open().await;
	let (peer, client) = (pair.peer.clone(), pair.client.clone());
	let seen = Rc::new(RefCell::new(Vec::new()));
	let notices = seen.clone();
	let (tx, mut effects) = tokio::sync::mpsc::channel(1);
	let root = peer
		.publish(
			"direct",
			direct::receiver(move |notice, session| {
				match notice {
					Notice::Message {
						text,
						reply,
						attachments,
						previews,
						..
					} => {
						assert!(previews.is_empty());
						assert!(reply.is_none());
						if text == "defer" {
							tx.try_send(session.host().defer_turn().unwrap()).unwrap();
						} else {
							assert_eq!(text, "file");
							assert_eq!(attachments.len(), 1);
							assert_eq!(attachments[0].description.name(), "note");
						}
						notices.borrow_mut().push("message");
					}
					Notice::Typing(on) => {
						assert!(on);
						notices.borrow_mut().push("typing");
					}
					Notice::HandRoom { label, room } => {
						assert_eq!(label, "Room one");
						session.tell(&room, "handed", &[]).unwrap();
						notices.borrow_mut().push("handRoom");
					}
					Notice::OfferRoom { label, link } => {
						assert_eq!((label, link), ("Room two", "room-link"));
						notices.borrow_mut().push("offerRoom");
					}
					Notice::HandArchive {
						directory,
						kind,
						conversation,
						archive,
					} => {
						assert_eq!(
							(directory, kind, conversation),
							("Directory one", ShareKind::Standing, None)
						);
						session.tell(&archive, "handed", &[]).unwrap();
						notices.borrow_mut().push("handArchive");
					}
					Notice::OfferArchive {
						directory,
						kind,
						conversation,
						link,
					} => {
						assert_eq!(
							(directory, kind, conversation, link),
							("Directory two", ShareKind::Direct, Some("peer"), "archive-link")
						);
						notices.borrow_mut().push("offerArchive");
					}
					Notice::Ready(_) => return Err("no ready receiver".into()),
				}
				Ok(Argument::Void)
			}),
		)
		.unwrap();
	let (target, direct) = pair.direct().await;
	let (tx, mut handed) = tokio::sync::mpsc::channel(2);
	let authority = client
		.session()
		.spawn(move |verb, args| {
			let verb = verb.ok_or("fixture requires a method")?;
			assert_eq!(verb, "handed");
			assert!(args.is_empty());
			tx.try_send(()).unwrap();
			Ok(Argument::Void)
		})
		.unwrap();
	direct.typing(true).unwrap();
	let offers: [(&str, Vec<Argument>); 4] = [
		("handRoom", vec!["Room one".into(), authority.clone().into()]),
		("offerRoom", vec!["Room two".into(), "room-link".into()]),
		(
			"handArchive",
			vec![
				"Directory one".into(),
				ShareKind::Standing.wire().into(),
				Argument::Void,
				authority.clone().into(),
			],
		),
		(
			"offerArchive",
			vec![
				"Directory two".into(),
				ShareKind::Direct.wire().into(),
				"peer".into(),
				"archive-link".into(),
			],
		),
	];
	for (verb, args) in &offers {
		client.session().send(&target, *verb, args).await.unwrap();
	}
	drop(offers);
	handed.recv().await.unwrap();
	handed.recv().await.unwrap();
	// The receiver's returned placeholder cannot acknowledge a deferred effect.
	let mut pending = Box::pin(direct.say("defer"));
	let mut effect =
		tokio::select! {r=effects.recv()=>r.unwrap(),_=&mut pending=>panic!("effect acknowledged before commit")};
	tokio::select! {biased; _=&mut pending=>panic!("early acknowledgement"),_=tokio::task::yield_now()=>{}}
	effect.break_with("storage refused").unwrap();
	assert!(pending.await.err().unwrap().to_string().contains("storage refused"));
	let args = [
		"file".into(),
		"file".into(),
		"note".into(),
		"text/plain".into(),
		Argument::Integer(1),
		authority.clone().into(),
		Argument::Integer(0),
		Argument::Integer(0),
		Argument::List(vec![authority.clone().into()]),
	];
	client.session().send(&target, "dm", &args).await.unwrap();
	assert!(
		client
			.session()
			.send(&target, "directReady", &[authority.clone().into()])
			.await
			.is_err()
	);
	assert!(
		client
			.session()
			.send(&target, "typing", &[true.into(), authority.clone().into()])
			.await
			.is_err()
	);
	assert!(
		client
			.session()
			.send(&target, "unknown", &[authority.clone().into()])
			.await
			.is_err()
	);
	assert_eq!(
		&*seen.borrow(),
		&[
			"typing",
			"handRoom",
			"offerRoom",
			"handArchive",
			"offerArchive",
			"message",
			"message"
		]
	);
	drop((direct, target, authority, args, client));
	pair.close(root).await;
}

struct Kinds(Rc<RefCell<Vec<ChangeKind>>>);
impl received_line::Changes for Kinds {
	type Reservation = ();
	fn reserve(&mut self, _: Proposal<'_, Attachment<Ref>>) -> Result<(), String> {
		Ok(())
	}
	fn commit(&mut self, (): (), change: LineChange<'_, '_, Attachment<Ref>>) {
		self.0.borrow_mut().push(change.kind);
	}
}

#[tokio::test]
async fn a_direct_line_carries_its_links_and_stays_a_line_when_emptied() {
	rooms_testing::local_set::run_within(Duration::from_secs(10), linked_lines()).await;
}
async fn linked_lines() {
	let pair = Pair::open().await;
	let peer = pair.peer.clone();
	let heard = Rc::new(RefCell::new(Vec::new()));
	let changes = Rc::new(RefCell::new(Vec::new()));
	let root = peer
		.publish("direct", {
			let (heard, changes) = (heard.clone(), changes.clone());
			direct::receiver(move |notice, session| {
				let Notice::Message {
					text,
					previews,
					links,
					attachments,
					..
				} = notice
				else {
					return Err("only lines are said here".into());
				};
				let id = LineId::new(heard.borrow().len() as u64 + 1).ok_or("line id")?;
				let line = received_line::behavior(
					id,
					"peer".into(),
					attachments,
					Posted::of(!links.is_empty(), text),
					|| true,
					Kinds(changes.clone()),
				)?;
				heard
					.borrow_mut()
					.push((text.to_owned(), previews.urls().len(), links.encode()));
				Ok(session.spawn(line).map_err(|e| e.to_string())?.into())
			})
		})
		.unwrap();
	let (target, direct) = pair.direct().await;
	let said = "see https://example.com/";
	let links = LineLinks::new([LineLink::new("transcript", "ocapn://abc.tcp-testing-only/s/one").unwrap()]).unwrap();
	let carried = Carried {
		previews: Selection::decode(said, r#"["https://example.com/"]"#).unwrap(),
		links: links.clone(),
		..Carried::default()
	};
	let linked = direct.say_carrying(said, &carried).await.unwrap().unwrap();
	let plain = direct.say("plain").await.unwrap().unwrap();
	assert_eq!(
		&*heard.borrow(),
		&[(said.into(), 1, links.encode()), ("plain".into(), 0, "[]".into())]
	);
	// A line that carries links is still a line with no text and no files.
	linked.refile("", &[]).await.unwrap();
	linked.withdraw().await.unwrap();
	plain.refile("", &[]).await.unwrap();
	assert_eq!(
		&*changes.borrow(),
		&[ChangeKind::Refiled, ChangeKind::Withdrawn, ChangeKind::Withdrawn]
	);
	drop((linked, plain, direct, target));
	pair.close(root).await;
}

#[tokio::test]
async fn a_direct_line_posted_without_words_announces_its_first_words_as_said() {
	rooms_testing::local_set::run_within(Duration::from_secs(10), unsaid_lines()).await;
}
async fn unsaid_lines() {
	let pair = Pair::open().await;
	let peer = pair.peer.clone();
	let changes = Rc::new(RefCell::new(Vec::new()));
	let root = peer
		.publish("direct", {
			let changes = changes.clone();
			direct::receiver(move |notice, session| {
				let Notice::Message {
					text,
					links,
					attachments,
					..
				} = notice
				else {
					return Err("only lines are said here".into());
				};
				let line = received_line::behavior(
					LineId::new(1).ok_or("line id")?,
					"peer".into(),
					attachments,
					Posted::of(!links.is_empty(), text),
					|| true,
					Kinds(changes.clone()),
				)?;
				Ok(session.spawn(line).map_err(|e| e.to_string())?.into())
			})
		})
		.unwrap();
	let (target, direct) = pair.direct().await;
	let links = LineLinks::new([LineLink::new("transcript", "ocapn://abc.tcp-testing-only/s/one").unwrap()]).unwrap();
	let carried = Carried {
		previews: Selection::default(),
		links,
		..Carried::default()
	};
	let line = direct.say_carrying("", &carried).await.unwrap().unwrap();
	line.edit("").await.unwrap();
	line.edit("the answer").await.unwrap();
	line.edit("the better answer").await.unwrap();
	assert_eq!(
		&*changes.borrow(),
		&[ChangeKind::Edited, ChangeKind::Said, ChangeKind::Edited],
		"the first words are said once and later words are edits"
	);
	drop((line, direct, target));
	pair.close(root).await;
}
