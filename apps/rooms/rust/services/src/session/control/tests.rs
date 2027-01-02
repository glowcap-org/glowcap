//! Control custody and wakeups are independent of a model consumer.
use super::*;

#[tokio::test]
async fn an_issue_in_progress_holds_access_commands_and_leaves_the_feed_available() {
	use futures_util::FutureExt;

	let access = RwLock::new(());
	let issue = RequestBody::AccessIssue {
		id: "bot".into(),
		label: "reader".into(),
		rights: "observer".into(),
		allow: Vec::new(),
	};
	let issuing = issue.access_turn(&access).await.unwrap();
	for body in [
		r#"{"verb":"access-list"}"#,
		r#"{"verb":"access-change","id":"bot","change":"pause"}"#,
		r#"{"verb":"access-revoke-entry","id":"bot","entry":{"slot":1,"generation":9}}"#,
		r#"{"verb":"access-forget","id":"bot"}"#,
		r#"{"verb":"access-share","id":"bot"}"#,
	] {
		let request: RequestBody = serde_json::from_str(body).unwrap();
		assert!(request.access_turn(&access).now_or_never().is_none(), "{body}");
	}
	assert!(
		RequestBody::Status {}
			.access_turn(&access)
			.now_or_never()
			.unwrap()
			.is_none()
	);
	drop(issuing);
	let share = RequestBody::AccessShare { id: "bot".into() };
	let sharing = share.access_turn(&access).now_or_never().unwrap().unwrap();
	let listing = RequestBody::AccessList {}
		.access_turn(&access)
		.now_or_never()
		.unwrap()
		.unwrap();
	assert!(issue.access_turn(&access).now_or_never().is_none());
	drop((sharing, listing));
	assert!(issue.access_turn(&access).now_or_never().unwrap().is_some());
}

#[test]
fn acquisition_socket_preserves_document_text_and_rejects_unknown_fields() {
	let intent = serde_json::to_string(&rooms_application::content::session::workspace::Intent::empty())
		.unwrap()
		.replace("\"standing\":\"\"", "\"standing\":\"\\ud800\"");
	for fields in [
		"\"kind\":\"workspace\",\"imports\":[]".to_owned(),
		"\"kind\":\"result\",\"operation\":\"original\",\"command_base\":0,\"name\":\"say\",\"args\":[],\"mappings\":[]".to_owned(),
	] {
		let body = format!("{{\"verb\":\"acquire\",\"id\":\"stable\",\"request\":{{{fields},\"base\":0,\"releases\":[],\"source\":null,\"intent\":{intent}}}}}");
		let request: RequestBody = serde_json::from_str(&body).unwrap();
		let RequestBody::Acquire { request, .. } = request else { panic!("acquisition required") };
		let encoded = serde_json::to_string(&request).unwrap();
		assert!(encoded.contains("\\ud800"), "socket replaced document text: {encoded}");
		let extra = body.replacen("\"base\":0", "\"unexpected\":true,\"base\":0", 1);
		assert!(serde_json::from_str::<RequestBody>(&extra).is_err());
	}
}

/// The socket names an overtaken candidate as a conflict, so `rooms session`
/// can plan it again instead of reporting a peer failure.
#[test]
fn an_overtaken_workspace_candidate_is_a_conflict() {
	let failure = peer_failure(rooms_glowcap::client::Error::WorkspaceConflict);
	assert!(failure.is_conflict(), "{failure:?}");
	assert_eq!(failure.retry, Retry::Soon.wire());
}
fn path() -> rooms_testing::scratch::Scratch {
	rooms_testing::scratch::Scratch::new("control")
}

#[tokio::test(flavor = "current_thread")]
async fn retired_worker_keeps_custody_until_socket_cleanup_finishes() {
	let path = path();
	let owner = worker::Owner::open(path.to_path_buf()).await.unwrap();
	assert!(worker::Owner::open(path.to_path_buf()).await.is_err());
	let retired = owner.close().await.unwrap();
	assert!(
		worker::Owner::open(path.to_path_buf()).await.is_err(),
		"retirement must retain the lease for socket cleanup"
	);
	drop(retired);
	let next = worker::Owner::open(path.to_path_buf()).await.unwrap();
	assert!(next.worker.read(Read::PageAfter(0)).await.unwrap()["gap"].is_null());
	drop(next.close().await.unwrap());
}

#[tokio::test(flavor = "current_thread")]
async fn only_committed_changes_wake_inbox_consumers() {
	let path = path();
	let owner = worker::Owner::open(path.to_path_buf()).await.unwrap();
	let mut updates = owner.worker.updates();
	owner.worker.event(json!({"text":"hello"})).await.unwrap();
	tokio::time::timeout(Duration::from_secs(2), updates.changed())
		.await
		.unwrap()
		.unwrap();
	let pending = owner.worker.read(Read::PageAfter(0)).await.unwrap();
	assert_eq!(pending["cursor"], 1);
	assert_eq!(pending["pending"][0]["text"], "hello");
	assert!(
		tokio::time::timeout(Duration::from_millis(20), updates.changed())
			.await
			.is_err(),
		"reading an unchanged inbox must not generate another wake"
	);
	owner.worker.ack(vec![1]).await.unwrap();
	tokio::time::timeout(Duration::from_secs(2), updates.changed())
		.await
		.unwrap()
		.unwrap();
	assert_eq!(owner.worker.read(Read::PageAfter(0)).await.unwrap()["remaining"], 0);
	drop(owner.close().await.unwrap());
}

#[tokio::test(flavor = "current_thread")]
async fn inbox_pages_survive_acknowledgment_and_restart_without_acknowledging_delivery() {
	let path = path();
	let owner = worker::Owner::open(path.to_path_buf()).await.unwrap();
	for id in 1..=130 {
		assert_eq!(
			owner.worker.event(json!({"text":format!("line-{id}")})).await.unwrap(),
			id
		);
	}
	let first = owner.worker.read(Read::PageAfter(0)).await.unwrap();
	assert_eq!(first["pending"].as_array().unwrap().len(), 64);
	assert_eq!(first["more"], true);
	let health = owner.worker.read(Read::Health).await.unwrap();
	assert_eq!(health, json!({"remaining":130,"gap":null,"cursor":first["cursor"]}));
	let second = owner.worker.read(Read::PageAfter(64)).await.unwrap();
	assert_eq!(second["cursor"], first["cursor"], "paging is not a journal mutation");
	assert_eq!(second["pending"][0]["id"], 65);
	assert_eq!(second["pending"][63]["id"], 128);
	assert_eq!(second["remaining"], 130, "reading must not acknowledge");
	owner.worker.ack(vec![1, 64, 65, 129]).await.unwrap();
	let second = owner.worker.read(Read::PageAfter(64)).await.unwrap();
	assert_eq!(
		second["pending"][0]["id"], 66,
		"acknowledgment must not shift the page position"
	);
	assert_eq!(second["pending"][63]["id"], 130);
	assert_eq!(second["more"], false);
	drop(owner.close().await.unwrap());
	let owner = worker::Owner::open(path.to_path_buf()).await.unwrap();
	let replay = owner.worker.read(Read::PageAfter(0)).await.unwrap();
	assert_eq!(replay["pending"][0]["id"], 2);
	assert_eq!(replay["remaining"], 126);
	assert_eq!(
		owner.worker.read(Read::PageAfter(128)).await.unwrap()["pending"][0]["id"],
		130
	);
	assert_eq!(owner.worker.event(json!({"text":"after-restart"})).await.unwrap(), 131);
	drop(owner.close().await.unwrap());
}

#[tokio::test(flavor = "current_thread")]
async fn a_second_control_cannot_remove_the_live_socket() {
	rooms_testing::local_set::run(async {
		let path = path();
		let config = crate::session::Config::parse(
			[format!("--state={}", path.display()), "--transport=tcp".into()],
			|_| None,
		)
		.unwrap()
		.unwrap();
		let mut peer = crate::session::Peer::open(config, Rc::new(|_| {})).await.unwrap();
		let mut control = Control::open(&peer, Rc::new(|_| {})).await.unwrap();
		assert!(Control::open(&peer, Rc::new(|_| {})).await.is_err());
		assert!(UnixStream::connect(path.join("control.sock")).await.is_ok());
		control.feed.inbox.event(json!({"text":"first"})).await.unwrap();
		let first = control.inbox(Read::PageAfter(0)).await.unwrap();
		let mut next = Box::pin(control.execute(RequestBody::Tick {
			wait: 2,
			after: first["cursor"].as_u64(),
			after_id: 1,
		}));
		assert!(
			tokio::time::timeout(Duration::from_millis(20), &mut next)
				.await
				.is_err(),
			"an unchanged pending batch should wait for a committed change"
		);
		control.feed.inbox.event(json!({"text":"second"})).await.unwrap();
		assert_eq!(next.await.unwrap()["remaining"], 2);
		for id in 3..=130 {
			control
				.feed
				.inbox
				.event(json!({"text":format!("line-{id}")}))
				.await
				.unwrap();
		}
		let first = control.inbox(Read::PageAfter(0)).await.unwrap();
		let second = tokio::time::timeout(
			Duration::from_secs(1),
			control.execute(RequestBody::Tick {
				wait: 30,
				after: first["cursor"].as_u64(),
				after_id: 64,
			}),
		)
		.await
		.unwrap()
		.unwrap();
		assert_eq!(
			second["pending"][0]["id"], 65,
			"a retained page must drain without a new wake"
		);
		assert_eq!(second["cursor"], first["cursor"]);
		assert_eq!(second["more"], true);
		control.detach().await;
		peer.close().await.unwrap();
		control.close().await.unwrap();
		assert!(!path.join("control.sock").exists());
	})
	.await;
}

#[test]
fn member_status_projects_membership_and_gap_advice() {
	let room = serde_json::from_str(
		r#"{"kind":"room","id":"r","directory":"d","name":"workshop","reconnect":"requested","draft":"private draft"}"#,
	)
	.unwrap();
	let status = member_status(
		&[room],
		&json!({"remaining":2,"gap":{
			"class":"uncertain","retry":"after-state-change","message":"private reason"
		}}),
	);
	assert_eq!(
		status,
		json!({"ok":true,"rooms":[{"name":"workshop","joined":false}],
        "inbox":{"remaining":2,"gap":{"class":"uncertain","retry":"after-state-change"}}})
	);
}

#[tokio::test(flavor = "current_thread")]
async fn the_private_socket_restores_the_startup_limit_while_the_host_refuses_work() {
	rooms_testing::local_set::run(async {
		let path = path();
		let config = crate::session::Config::parse(
			[
				format!("--state={}", path.display()),
				"--transport=tcp".into(),
				"--memory-ceiling=67108864".into(),
			],
			|_| None,
		)
		.unwrap()
		.unwrap();
		let mut peer = crate::session::Peer::open(config, Rc::new(|_| {})).await.unwrap();
		let mut control = Control::open(&peer, Rc::new(|error| panic!("{error}"))).await.unwrap();
		let memory = async |limit: Option<&str>| -> Value {
			let mut stream = UnixStream::connect(path.join("control.sock")).await.unwrap();
			let request = json!({"verb":"memory","limit":limit});
			stream.write_all(format!("{request}\n").as_bytes()).await.unwrap();
			let mut line = String::new();
			BufReader::new(stream).read_line(&mut line).await.unwrap();
			serde_json::from_str(&line).unwrap()
		};
		let check = async {
			let initial = memory(None).await;
			assert_eq!(initial["startup_bytes"], "67108864");
			let least = initial["least_bytes"].as_str().unwrap();
			let tight = memory(Some(least)).await;
			assert_eq!(tight["limit_bytes"], least, "{tight}");
			assert_eq!(tight["refusing"], true);
			for invalid in ["1", "0", "+1", "67108865", "18446744073709551616"] {
				assert_eq!(memory(Some(invalid)).await["ok"], false);
				assert_eq!(memory(None).await["limit_bytes"], least);
			}
			for _ in 0..2 {
				let restored = memory(Some("startup")).await;
				assert_eq!(restored["limit_bytes"], initial["startup_bytes"]);
				assert_eq!(restored["refusing"], false);
			}
			assert_eq!(control.execute(RequestBody::Status {}).await.unwrap()["ok"], true);
		};
		tokio::select! {
			() = control.serve(std::future::pending()) => panic!("control stopped"),
			() = check => (),
			() = tokio::time::sleep(Duration::from_secs(5)) => panic!("memory control stalled"),
		}
		control.detach().await;
		peer.close().await.unwrap();
		control.close().await.unwrap();
	})
	.await;
}
