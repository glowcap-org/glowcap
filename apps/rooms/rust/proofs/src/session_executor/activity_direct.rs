//! Shared activity owns direct lines without viewers. Acquisition replay does
//! not resolve a retired presentation occurrence into new authority.
use super::*;
use rooms_application::{
	content::session::workspace,
	room::{act::Act, carries::Carried, message::LineId, place::Place, tail},
};
use rooms_glowcap::client::workspace::Workspace;
use std::cell::RefCell;

pub(super) async fn run(
	host: &Host,
	exporter: &Host,
	owner: &managed::Session<Platform>,
	source: &Ref,
	control: &Ref,
	reciprocal: &RefCell<Option<Ref>>,
) {
	let workspace = Workspace::local(host.clone(), Platform::default(), source.clone());
	let intent = workspace.snapshot().await.unwrap().intent;
	let workspace::Conversation::Direct(row) = &intent.conversations.as_slice()[0] else {
		unreachable!()
	};
	let target = managed::MembershipTarget::Direct(row.id.text().as_str().unwrap().into());
	let mut receive = owner.activity_receivers()(&target);
	let mut membership = owner
		.supervise_direct(
			row,
			&mut realization::Entropy::seeded(601),
			move |verb, arguments, delivering, origin| {
				receive(managed::MembershipEvent::Direct {
					verb,
					arguments,
					delivering,
					origin,
				})
			},
		)
		.await
		.unwrap();
	membership.ready().await.unwrap();
	let before = owner.activity().token(owner.activity().cursor()).unwrap();
	let inbox = reciprocal.borrow().as_ref().unwrap().clone();
	let reply = exporter.spawn(|_, _| Ok(Argument::Void)).unwrap();
	let links = crate::line_links();
	let carried = Carried {
		links: links.clone(),
		place: Place::DirectSession,
		..Carried::default()
	};
	let mut said = vec!["without a viewer".into(), reply.into()];
	tail::direct(&mut rooms_glowcap::Arguments, &carried, &mut said);
	let line = exporter
		.send(&inbox, rooms_application::direct::DM, &said)
		.await
		.unwrap();
	let line = Ref::try_from(&line).unwrap();
	// No reader or listener has been created. The session owns this line.
	exporter
		.send(&line, "edit", &["edited before viewing".into()])
		.await
		.unwrap();
	let reader = workspace.activity_reader().await.unwrap();
	let initial: serde_json::Value = serde_json::from_str(&reader.read(&before, false).await.unwrap()).unwrap();
	let token = initial["cursor"].as_str().unwrap();
	assert_eq!(initial["incoming"], "directAccess");
	assert!(initial["data"].as_str().unwrap().contains("without a viewer"));
	let edited: serde_json::Value = serde_json::from_str(&reader.read(token, false).await.unwrap()).unwrap();
	assert!(edited["data"].as_str().unwrap().contains("edited before viewing"));
	// Both its links and its composer survive the edit.
	for event in [&initial, &edited] {
		let data: serde_json::Value = serde_json::from_str(event["data"].as_str().unwrap()).unwrap();
		assert_eq!(data["notice"]["links"], serde_json::to_value(&links).unwrap());
		assert_eq!(data["notice"]["place"], "direct-session");
	}
	super::activity_archives::run(
		host,
		exporter,
		owner,
		source,
		control,
		&inbox,
		edited["cursor"].as_str().unwrap(),
	)
	.await;
	numbered(exporter, owner, &reader, &inbox).await;

	let destination = requests::coordinate(custody::Role::DirectAccess, 91);
	let candidate = workspace.snapshot().await.unwrap();
	let mut intent = candidate.intent.clone();
	let mut received = (**row).clone();
	received.id = rooms_application::fields::Text::new("received".into()).unwrap();
	received.access = Some(destination.key.retag());
	received.inbox = None;
	received.lines = List::default();
	let mut conversations = intent.conversations.as_slice().to_vec();
	conversations.push(workspace::Conversation::Direct(Box::new(received)));
	intent.conversations = List::new(conversations).unwrap();
	let acquisition = workspace
		.prepare_activity_acquisition(token, destination, None, candidate.revision, &[], &intent)
		.await
		.unwrap();
	acquisition.submit().await.unwrap();
	let saved = owner.restore_custody(&[destination]).await.unwrap();
	assert_eq!(
		host.send(&saved[0], "retained-route", &[]).await.unwrap(),
		Argument::Void
	);

	let before = owner.activity().token(owner.activity().cursor()).unwrap();
	exporter.send(&line, "withdraw", &[]).await.unwrap();
	let withdrawn: serde_json::Value = serde_json::from_str(&reader.read(&before, false).await.unwrap()).unwrap();
	let data: serde_json::Value = serde_json::from_str(withdrawn["data"].as_str().unwrap()).unwrap();
	assert_eq!(data["notice"]["marker"]["change"], "withdrawn");
	assert_eq!(
		data["notice"]["links"],
		serde_json::json!([]),
		"a withdrawn line links nothing"
	);
	assert!(
		exporter
			.send(&line, "edit", &["after withdrawal".into()])
			.await
			.is_err()
	);
	windowed(exporter, &inbox).await;
	membership.close().await.unwrap();
	// The original callback is now retired. Exact replay owns its receipt;
	// a fresh mutation may not acquire from the same old event token.
	let revision = workspace.snapshot().await.unwrap().revision;
	acquisition.submit().await.unwrap();
	assert_eq!(workspace.snapshot().await.unwrap().revision, revision);
	assert!(
		workspace
			.prepare_activity_acquisition(token, destination, None, candidate.revision, &[], &intent)
			.await
			.is_err(),
		"retired incoming authority refuses before new preparation"
	);
	drop((acquisition, saved, reader));
	owner.replace_workspace(&candidate.intent).await.unwrap();
}

/// A direct line states its author's number and act. The receiver's page sees
/// both, and a number the peer already sent is refused with no new event.
async fn numbered(
	exporter: &Host,
	owner: &managed::Session<Platform>,
	reader: &rooms_glowcap::client::workspace::ActivityReader<Platform>,
	inbox: &Ref,
) {
	let on = concat!("oca", "pn://abc.tcp-testing-only/s/one");
	let carried = Carried {
		number: LineId::new(41),
		act: Some(Act::new(on, "stop", b"").unwrap()),
		..Carried::default()
	};
	let say = |text: &str| {
		let reply = exporter.spawn(|_, _| Ok(Argument::Void)).unwrap();
		let mut said = vec![text.into(), reply.into()];
		tail::direct(&mut rooms_glowcap::Arguments, &carried, &mut said);
		said
	};
	let before = owner.activity().token(owner.activity().cursor()).unwrap();
	exporter
		.send(inbox, rooms_application::direct::DM, &say("numbered"))
		.await
		.unwrap();
	let event: serde_json::Value = serde_json::from_str(&reader.read(&before, false).await.unwrap()).unwrap();
	let data: serde_json::Value = serde_json::from_str(event["data"].as_str().unwrap()).unwrap();
	assert_eq!(data["notice"]["text"], "numbered");
	assert_eq!(data["notice"]["author"], "peer");
	assert_eq!(data["notice"]["number"], 41);
	assert_eq!(data["notice"]["act"], serde_json::json!([on, "stop", ""]));
	let kept = owner.activity().cursor();
	assert!(
		exporter
			.send(inbox, rooms_application::direct::DM, &say("again"))
			.await
			.is_err(),
		"a number the peer already sent is refused"
	);
	assert_eq!(owner.activity().cursor(), kept, "a refused repeat leaves no event");
	// A plain line on a route with no reply says `false` in the reply slot and
	// still carries its number.
	let plain = Carried {
		number: LineId::new(42),
		..Carried::default()
	};
	let before = owner.activity().token(kept).unwrap();
	let mut said = vec!["plain".into(), Argument::Boolean(false)];
	tail::direct(&mut rooms_glowcap::Arguments, &plain, &mut said);
	exporter
		.send(inbox, rooms_application::direct::DM, &said)
		.await
		.unwrap();
	let event: serde_json::Value = serde_json::from_str(&reader.read(&before, false).await.unwrap()).unwrap();
	let data: serde_json::Value = serde_json::from_str(event["data"].as_str().unwrap()).unwrap();
	assert_eq!(
		(data["notice"]["text"].as_str(), data["notice"]["number"].as_u64()),
		(Some("plain"), Some(42))
	);
}

/// A session keeps receiving direct lines for as long as it runs. The newest
/// stay open to their author's edits, and the oldest give that up to make
/// room.
async fn windowed(exporter: &Host, inbox: &Ref) {
	let mut lines = Vec::new();
	for number in 0..2 * managed::EDITABLE_LINES as u64 {
		let carried = Carried {
			number: LineId::new(100 + number),
			..Carried::default()
		};
		let mut said = vec!["one of many".into(), Argument::Boolean(false)];
		tail::direct(&mut rooms_glowcap::Arguments, &carried, &mut said);
		let line = exporter
			.send(inbox, rooms_application::direct::DM, &said)
			.await
			.unwrap_or_else(|error| panic!("line {number} was refused: {error:?}"));
		lines.push(Ref::try_from(&line).unwrap());
	}
	let edit = |line: &Ref| exporter.send(line, "edit", &["edited".into()]);
	assert!(edit(&lines[0]).await.is_err(), "the oldest line stayed editable");
	edit(lines.last().unwrap()).await.unwrap();
	edit(&lines[lines.len() - managed::EDITABLE_LINES]).await.unwrap();
}
