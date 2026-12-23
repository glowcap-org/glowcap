use super::*;
use crate::deployment::Fault;
use rooms_application::room::policy::RoomPolicy;

#[tokio::test]
async fn reset_recovery_refuses_incompatible_work_before_opening_a_runtime() -> Result<()> {
	let root = std::env::temp_dir().join(operation()?);
	fs::create_dir_all(root.join("console"))?;
	let controller = Controller::new(root.join("console/view/status.json"), UnixDatagram::unbound()?);
	fs::write(reset::pending(&root), "{}")?;
	for (caller, message) in [
		(Caller::Observe, reset::INTERRUPTED),
		(
			Caller::Host {
				confirm: None,
				apply: true,
				node: None,
				detail: false,
				expected: None,
			},
			reset::INTERRUPTED,
		),
		(Caller::Reset(None), reset::REBUILD),
	] {
		if matches!(caller, Caller::Reset(_)) {
			fs::rename(reset::pending(&root), reset::rebuilding(&root))?;
		}
		let (reply, _) = once(None, &root, &controller, caller).await?;
		assert_eq!(reply["ok"], false);
		assert_eq!(reply["converged"], false);
		assert_eq!(reply["summary"], message);
		assert_eq!(reply["failure"], message);
		assert_eq!(reply["conditions"], json!({}));
		assert_eq!(reply["offers"], json!({}));
	}
	fs::remove_dir_all(root)?;
	Ok(())
}

#[test]
fn reset_failure_and_status_agree_on_the_next_host_action() -> Result<()> {
	let root = std::env::temp_dir().join(operation()?);
	fs::create_dir_all(root.join("console/view"))?;
	let controller = Controller::new(root.join("console/view/status.json"), UnixDatagram::unbound()?);
	fs::write(reset::pending(&root), "{}")?;
	for message in [reset::INTERRUPTED, reset::REBUILD] {
		let mut run = Run::new(&controller, Caller::Reset(Some("confirmed")))?;
		run.report.block(&Step::Deployment, "Host operation failed".into());
		let (reply, _) = run.finish(&root)?;
		assert_eq!(reply["summary"], message);
		assert_eq!(transport::control(&root, None)?["summary"], message);
		assert_eq!(reply["failure"], "Host operation failed");
		assert_eq!(reply["converged"], false);
		if message == reset::INTERRUPTED {
			fs::rename(reset::pending(&root), reset::rebuilding(&root))?;
		}
	}
	fs::remove_dir_all(root)?;
	Ok(())
}
#[test]
fn withdrawal_during_checks_leaves_the_first_change_pending() -> Result<()> {
	let root = std::env::temp_dir().join(operation()?);
	fs::create_dir(&root)?;
	let (socket, sender) = UnixDatagram::pair()?;
	socket.set_nonblocking(true)?;
	let mut controller = Controller::new(root.join("status.json"), socket);
	let cfg: Baseline = serde_json::from_value(json!({"owner":"pat"}))?;
	let offer = run::Offer::default();
	let mut run = Run::new(
		&controller,
		Caller::Operator {
			before: &offer,
			node: "owner",
		},
	)?;
	run.report.target(&cfg, cfg.schedule(&Scope::All)?.dependencies)?;
	run.checking()?;
	let checking: Value = serde_json::from_slice(&fs::read(&controller.path)?)?;
	sender.send(&serde_json::to_vec(
		&json!({"revision":checking["revision"],"work":{"action":"withdraw"}}),
	)?)?;
	let change = Observation::new(None, Some(Change::Register("pat".into())));
	run.observe(&Step::Owner, change.clone());
	assert!(!run.proceed(&Step::Owner, &change));
	let (report, _) = run.finish(&root)?;
	assert_eq!(report["conditions"]["owner"]["status"], "pending");
	assert!(report["failure"].as_str().unwrap().starts_with("Approval withdrawn"));
	assert_eq!(report["converged"], false);
	assert!(report["active"].is_null());
	// The receipt tells a withdrawal from a step that failed on its own.
	let revision = operation()?;
	let mut failed = report.clone();
	failed["failure"] = json!("Container failed to start");
	controller.publish_repair(&revision, "owner", report)?;
	controller.publish_repair(&revision, "owner", failed)?;
	let withdrawn: Vec<_> = controller
		.receipts
		.iter()
		.map(|receipt| &receipt["withdrawn"])
		.collect();
	assert_eq!(withdrawn, [&json!(false), &json!(true)]);
	fs::remove_dir_all(root)?;
	Ok(())
}
#[test]
fn withdrawal_is_scoped_to_the_current_approval() -> Result<()> {
	let (socket, sender) = UnixDatagram::pair()?;
	socket.set_nonblocking(true)?;
	let controller = Controller::new(PathBuf::new(), socket);
	let revision = operation()?;
	let withdraw = |id: &str| {
		sender.send(
			json!({"revision":id,"work":{"action":"withdraw"}})
				.to_string()
				.as_bytes(),
		)
	};
	withdraw(&operation()?)?;
	controller.boundary(&revision)?;
	withdraw(&revision)?;
	assert!(controller.boundary(&revision).is_err());
	controller.boundary(&operation()?)?;
	Ok(())
}
#[test]
fn an_uncertain_seat_never_owns_the_next_operator_plan() -> Result<()> {
	let root = std::env::temp_dir().join(operation()?);
	fs::create_dir(&root)?;
	let mut controller = Controller::new(root.join("status.json"), UnixDatagram::unbound()?);
	let cfg: Baseline = serde_json::from_value(
		json!({"owner":"pat","rooms":[{"name":"work","policy":"private","admit":["desk"]}],"bots":{"desk":{"state":"running","harness":"claude","permission":"safe"}}}),
	)?;
	let grant = admission::declarations(&cfg, &cfg.generation()?).pop().unwrap();
	let seat = grant.seat("desk")?;
	let mut admission = Run::new(
		&controller,
		Caller::Admission {
			grant: &grant,
			seat: &seat,
		},
	)?;
	admission.report.fail(
		true,
		&Step::Seat("desk".into(), "work".into()),
		&Fault::from(std::io::Error::other("/host/path refused")),
		"Check the seat.",
	);
	admission.report.fail(
		false,
		&Step::Room("work".into()),
		&Fault::from("no confirmed seat in work"),
		"Check the room.",
	);
	admission.report.fail(
		false,
		&Step::Agent("desk".into()),
		&Fault::from(format!("expected a private directory at {}", root.display())),
		"Check the bot.",
	);
	let (failed, _) = admission.finish(&root)?;
	assert!(!failed.to_string().contains(root.to_str().unwrap()));
	assert_eq!(failed["conditions"]["seat/desk/work"]["status"], "unknown");
	// Only a sentence this module wrote reaches the page, whatever the other error says.
	assert!(!failed.to_string().contains("/host/path"));
	assert!(failed.to_string().contains("no confirmed seat in work"));
	let mut next = Run::new(&controller, Caller::Observe)?;
	next.target(&cfg, cfg.schedule(&Scope::All)?.dependencies)?;
	next.observe(&Step::Owner, Observation::new(Some("session".into()), None));
	let policy = Observation::new(
		Some("room".into()),
		Some(Change::Policy {
			from: RoomPolicy::Open,
			to: RoomPolicy::Private,
		}),
	);
	next.observe(&Step::Room("work".into()), policy.clone());
	let (mut report, offer) = next.finish(&root)?;
	let req = Request {
		revision: report["revision"].as_str().unwrap().into(),
		work: Action::Approve {
			node: "room/work".into(),
		},
	};
	assert!(req.allowed(&report));

	// The directory can withdraw only the run it actually sees. Even
	// the compact view must carry the selected row and review identity.
	controller.socket.set_nonblocking(true)?;
	let mut applying = Run::new(
		&controller,
		Caller::Operator {
			before: &offer,
			node: "room/work",
		},
	)?;
	applying.target(&cfg, cfg.schedule(&Scope::parse("room/work").unwrap())?.dependencies)?;
	applying.checking()?;
	let checking: Value = serde_json::from_slice(&fs::read(&controller.path)?)?;
	assert!(!req.allowed(&checking));
	assert!(checking["summary"].as_str().unwrap().starts_with("Checking"));
	let key = Step::Room("work".into());
	applying.observe(&Step::Owner, Observation::new(Some("session".into()), None));
	applying.observe(&key, policy.clone());
	assert!(applying.proceed(&key, &policy));
	let mut active: Value = serde_json::from_slice(&fs::read(&controller.path)?)?;
	let withdraw = Request {
		revision: active["revision"].as_str().unwrap().into(),
		work: Action::Withdraw {},
	};
	assert!(withdraw.allowed(&checking));
	assert!(withdraw.allowed(&active));
	assert!(!withdraw.allowed(&report));
	assert!(!req.allowed(&active));
	active["summary"] = json!("x".repeat(MAX_VIEW));
	controller.publish(&mut active)?;
	assert!(withdraw.allowed(&active));
	assert_eq!(active["active"], json!({"request":req.revision,"node":"room/work"}));

	applying.observe(&key, Observation::new(Some("room".into()), None));
	let (result, _) = applying.finish(&root)?;
	controller.publish_repair(&req.revision, "room/work", result)?;
	let repaired: Value = serde_json::from_slice(&fs::read(&controller.path)?)?;
	assert_eq!(repaired["receipts"][0]["request"], req.revision);
	assert_eq!(repaired["receipts"][0]["verified"], true);
	assert_eq!(repaired["conditions"]["room/work"]["status"], "current");
	assert_eq!(repaired["conditions"]["bot/desk"]["status"], "unchecked");
	assert_eq!(repaired["converged"], false);
	assert!(repaired["summary"].as_str().unwrap().contains("Checking the rest"));
	for i in 0..10 {
		controller.publish_repair(
			&i.to_string(),
			"room/work",
			json!({"format":REVIEW_FORMAT,"ok":true,"converged":true}),
		)?;
	}
	controller.pause(false)?;
	let pause: Value = serde_json::from_slice(&fs::read(&controller.path)?)?;
	assert_eq!(pause["ok"], true);
	assert_eq!(pause["converged"], false);
	assert_eq!(pause["receipts"][0]["request"], "9");
	report["summary"] = json!("x".repeat(MAX_VIEW));
	controller.publish(&mut report)?;
	assert!(!req.allowed(&report));
	assert_eq!(report["ok"], true);
	assert_eq!(report["converged"], false);
	assert_eq!(report["receipts"].as_array().unwrap().len(), 8);
	assert_eq!(report["receipts"][7]["request"], "2");
	assert!(fs::metadata(&controller.path)?.len() < MAX_VIEW as u64);
	fs::remove_dir_all(root)?;
	Ok(())
}

#[test]
fn host_verification_names_the_scope_it_checked() -> Result<()> {
	let root = std::env::temp_dir().join(operation()?);
	let mut controller = Controller::new(root.join("status.json"), UnixDatagram::unbound()?);
	let cfg: Baseline = serde_json::from_value(json!({
		"owner":"pat", "rooms":[{"name":"work","policy":"private"}]
	}))?;
	let generation = cfg.generation()?;
	for detail in [false, true] {
		let mut run = Run::new(
			&controller,
			Caller::Host {
				confirm: None,
				detail,
				expected: Some(&generation),
				apply: false,
				node: Some("owner"),
			},
		)?;
		run.target(&cfg, cfg.schedule(&Scope::parse("owner").unwrap())?.dependencies)?;
		run.observe(&Step::Owner, Observation::new(None, None));
		let (mut report, _) = run.finish(&root)?;
		assert_eq!(report["format"], "rooms.plan.v1");
		assert!(controller.publish_repair("review", "owner", report.clone()).is_err());
		assert!(controller.receipts.is_empty());
		assert!(!is_review(&report));
		report["format"] = json!(REVIEW_FORMAT);
		assert!(!is_review(&report));
		assert!(controller.publish(&mut report).is_err());
		assert_eq!(report["node"], "owner");
		assert_eq!(report["converged"], true);
		assert_eq!(report["summary"], "Verified owner and its prerequisites.");
	}
	Ok(())
}

#[tokio::test]
async fn host_refuses_a_replaced_target_before_inventory() -> Result<()> {
	let root = std::env::temp_dir().join(operation()?);
	fs::create_dir_all(root.join("console"))?;
	let controller = Controller::new(root.join("console/view/status.json"), UnixDatagram::unbound()?);
	let mut cfg: Baseline = serde_json::from_value(json!({
		"owner":"pat", "rooms":[{"name":"work","policy":"private"}]
	}))?;
	let reviewed = cfg.generation()?;
	cfg.owner = "lee".into();
	cfg.save(&root)?;
	for apply in [false, true] {
		let reply = controller
			.host(
				&root,
				None,
				HostRequest {
					maintenance: None,
					action: HostAction::Plan {
						confirm: None,
						expected: Some(reviewed.clone()),
						apply,
						node: Some("owner".into()),
						detail: true,
					},
				},
			)
			.await?;
		assert_eq!(reply["ok"], false);
		assert_eq!(reply["converged"], false);
		assert_eq!(reply["generation"], cfg.generation()?);
		assert!(
			reply["failure"].as_str().unwrap().contains("Saved target changed"),
			"{reply}"
		);
		assert_eq!(reply["offers"], json!({}));
	}
	fs::remove_dir_all(root)?;
	Ok(())
}
