//! Real foreign reads use viewer admission and the retained original callback.
use super::*;
use rooms_application::room::{author::Author, tail};
use rooms_glowcap::client::workspace::Workspace;

pub(super) async fn run(
	host: &Host,
	owner: &managed::Session<Platform>,
	platform: &Platform,
	source: &Ref,
	control: &Ref,
	callback: &Ref,
) {
	let local = Workspace::local(host.clone(), platform.clone(), source.clone());
	let _local_reader = local.activity_reader().await.expect("local activity reader");
	let viewer = Host::from_seed([174; 32]).unwrap();
	let (client, accepted) = management::connect(host, &viewer, source).await;
	let fetched = management::bootstrap(&client).await;
	let remote = Workspace::new(client, fetched.reference().clone());
	let reader = remote.activity_reader().await.unwrap();
	let blob = host
		.spawn(|verb, args| {
			let verb = verb.ok_or("fixture requires a method")?;
			if verb != "read" || !matches!(args, [Argument::Integer(0), Argument::Integer(4)]) {
				return Err("invalid blob read".into());
			}
			Ok(Argument::Bytes(vec![1, 2, 3, 4]))
		})
		.unwrap();
	let wall = || rooms_runtime::wall_clock::WallClock::unix_millis(platform).unwrap();
	let before = wall();
	let links = crate::line_links();
	let author = Author::parse("88888888888888888888888888888888").unwrap();
	let mut said = vec![
		"member".into(),
		"Retained activity".into(),
		"file".into(),
		"retained.bin".into(),
		"application/octet-stream".into(),
		4.into(),
		blob.into(),
		0.into(),
		0.into(),
	];
	tail::notice(
		&mut rooms_glowcap::Arguments,
		tail::Line {
			author: Some(author),
			previews: &Default::default(),
			links: &links,
			place: Default::default(),
			act: None,
		},
		None,
		&mut said,
	);
	host.send(callback, "notify", &said).await.unwrap();
	let reply: serde_json::Value = serde_json::from_str(&reader.read("", false).await.unwrap()).unwrap();
	let token = reply["cursor"].as_str().unwrap();
	assert!(reply["data"].as_str().unwrap().contains("Retained activity"));
	let data: serde_json::Value = serde_json::from_str(reply["data"].as_str().unwrap()).unwrap();
	assert_eq!(
		data["notice"]["links"],
		serde_json::to_value(&links).unwrap(),
		"a page is told the links a room's line carries"
	);
	assert_eq!(data["notice"]["roomAuthor"], serde_json::json!(author));
	assert_eq!(reply["files"][0]["name"], "retained.bin");
	let at = reply["at"].as_u64().expect("the journal's time for the event");
	assert!((before..=wall()).contains(&at), "{at}");
	assert_eq!(reply["head"], token, "the newest event is where the journal ends");
	// A cursor from another run of the session names that run, by its code.
	let (incarnation, _) = token.split_once(':').unwrap();
	let foreign = format!("{}:0", "0".repeat(incarnation.len()));
	let stale = reader.read(&foreign, false).await.unwrap_err();
	assert_eq!(
		stale.failure_code(),
		Some(rooms_application::failure::FailureCode::ActivityCursorStale),
		"{stale}"
	);
	let policy = rooms_glowcap::policy::descriptor().unwrap();
	let terms = policy
		.value_for_kind(
			session::KIND,
			&[rooms_application::content::permissions::Permission::ObserveWorkspace.key()],
			&[],
		)
		.unwrap();
	let (observer, _) = owner.derive(terms, 1, ControlPowers::default()).await.unwrap();
	let observing = Workspace::local(host.clone(), platform.clone(), observer);
	let observed = observing.activity_reader().await.unwrap();
	let delivery: serde_json::Value = serde_json::from_str(&observed.read("", false).await.unwrap()).unwrap();
	assert!(delivery["data"].as_str().unwrap().contains("Retained activity"));
	assert_eq!(delivery["at"], at, "a later reader is told when the event happened");
	assert!(
		observing
			.activity_file(delivery["cursor"].as_str().unwrap(), 0)
			.await
			.is_err(),
		"an observer needs ReadFile to acquire byte access"
	);
	assert!(
		observed.read(token, false).await.is_ok(),
		"unreadable files do not stop activity"
	);
	let file = remote.activity_file(token, 0).await.unwrap();
	assert_eq!(
		viewer
			.send(&file, "read", &[0.into(), 4.into()])
			.await
			.unwrap()
			.as_bytes()
			.unwrap(),
		[1, 2, 3, 4]
	);
	assert!(viewer.send(&file, "write", &[]).await.is_err());
	let delivered = owner
		.activity()
		.receive_after(host, platform.clone(), 0, false)
		.await
		.unwrap();
	assert!(delivered.event.is_some());
	assert!(!delivered.unavailable);
	assert_eq!(owner.activity().token(delivered.cursor).unwrap(), token);
	// A numerically equal cursor from another lifetime must never retarget.
	let mut stale = token.as_bytes().to_vec();
	stale[0] = if stale[0] == b'0' { b'1' } else { b'0' };
	assert!(reader.read(std::str::from_utf8(&stale).unwrap(), false).await.is_err());
	publication_results::lifecycle(host, control, "pause").await;
	assert!(
		reader.read(token, false).await.is_err(),
		"returned reader retains viewer admission"
	);
	assert!(
		viewer.send(&file, "read", &[0.into(), 4.into()]).await.is_err(),
		"retained file checks paused source"
	);
	let unavailable = owner
		.activity()
		.receive_after(host, platform.clone(), 0, false)
		.await
		.unwrap();
	assert!(unavailable.unavailable, "source pause invalidates queued presentation");
	assert!(unavailable.event.is_none());
	publication_results::lifecycle(host, control, "resume").await;
	let reply: serde_json::Value = serde_json::from_str(&reader.read("", false).await.unwrap()).unwrap();
	assert_eq!(reply["cursor"], token, "resumed source preserves event identity");
	assert_eq!(
		viewer
			.send(&file, "read", &[0.into(), 4.into()])
			.await
			.unwrap()
			.as_bytes()
			.unwrap(),
		[1, 2, 3, 4]
	);
	for (baseline, attempted) in [(false, true), (true, false)] {
		let carries = |group: bool| {
			let mut args = vec!["room".into(), "".into(), "carries".into()];
			if group {
				args.push("presence-moments".into());
			}
			args
		};
		host.send(callback, "notify", &carries(baseline)).await.unwrap();
		let before = owner.activity().cursor();
		platform.fail_wall.set(true);
		let refused = host.send(callback, "notify", &carries(attempted)).await;
		platform.fail_wall.set(false);
		let failure = refused.unwrap_err();
		assert!(
			failure
				.to_string()
				.contains(&rooms_runtime::wall_clock::Error::BeforeEpoch.to_string()),
			"{failure}"
		);
		assert_eq!(owner.activity().cursor(), before);
		let mut noncanonical = carries(attempted);
		noncanonical[0] = "Bo".into();
		noncanonical[1] = "Ordinary text".into();
		host.send(callback, "notify", &noncanonical).await.unwrap();
		let before = owner.activity().cursor();
		host.send(
			callback,
			"notify",
			&["room".into(), "Bo joined".into(), "join".into(), "Bo".into()],
		)
		.await
		.unwrap();
		let cursor = owner.activity().token(before).unwrap();
		let page: serde_json::Value = serde_json::from_str(&reader.read(&cursor, false).await.unwrap()).unwrap();
		let data: serde_json::Value = serde_json::from_str(page["data"].as_str().unwrap()).unwrap();
		assert_eq!(
			data["notice"]["metadata"]["presenceMoment"].as_bool(),
			baseline.then_some(true)
		);
	}
	viewer.close(PendingWork::Cancel).await.unwrap();
	drop((file, reader, remote, fetched, accepted));
}
