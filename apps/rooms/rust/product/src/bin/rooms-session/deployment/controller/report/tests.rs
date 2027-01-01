use super::super::{Change, Scope, live::Management, run::Plan};
use super::*;
use crate::deployment::baseline::SHARED;
use rooms_application::room::policy::RoomPolicy;
#[test]
fn the_page_reads_the_controller_projection() -> Result<()> {
	let expected: Value = serde_json::from_str(include_str!(
		"../../../../../../../../test/ui/operations/deployment/sample.json"
	))?;
	let cfg: Baseline = serde_json::from_value(expected["target"].clone())?;
	let mut report = Report::default();
	report.target(&cfg, cfg.schedule(&Scope::All)?.dependencies)?;
	for key in [
		&Step::Owner,
		&Step::Session("desk".into()),
		&Step::Agent("desk".into()),
		&Step::Operation(SHARED.into(), "diagnostics".into()),
	] {
		report.observe(key, &Observation::new(None, None));
	}
	report.observe(
		&Step::Control("desk".into(), SHARED.into()),
		&Observation::new(None, Some(Change::Control(Some([1; 32])))),
	);
	report.fail(
		true,
		&Step::Room("desk".into()),
		&Fault::from("Room creation unconfirmed"),
		"Check the room.",
	);
	report.observe(
		&Step::Seat("desk".into(), "desk".into()),
		&Observation::new(None, Some(Change::Seat)),
	);
	let view = report.view("review", Publication::Review);
	for (key, value) in expected.as_object().unwrap() {
		assert_eq!(view[key], *value, "{key}");
	}
	Ok(())
}

#[test]
fn a_new_manager_can_prepare_its_session_before_the_room_or_agent() -> Result<()> {
	let cfg: Baseline = serde_json::from_value(json!({
		"owner":"pat", "rooms":[{"name":"work","manager":"desk","policy":"private"}],
		"bots":{"desk":{"state":"running","harness":"pi","permission":"full"}}
	}))?;
	let mut report = Report::default();
	report.target(&cfg, cfg.schedule(&Scope::All)?.dependencies)?;
	report.observe(&Step::Owner, &Observation::new(None, None));
	let session = Step::Session("desk".into());
	let room = Step::Room("work".into());
	let pending = |change| Observation::new(None, Some(change));
	let prepare = pending(Change::Prepare {
		previous: None,
		files: vec!["bot.env"],
		contents: [0; 32],
		project: None,
		agent: None,
	});
	report.observe(&session, &prepare);
	report.observe(
		&room,
		&pending(Change::Manage {
			policy: RoomPolicy::Private,
			source: Management::Create,
		}),
	);
	report.observe(&Step::Agent("desk".into()), &pending(Change::Start));
	let (rows, offers) = report.rows(true);
	assert_eq!(rows["room/work"]["needs"], json!(["session/desk"]));
	assert_eq!(offers, json!({"session/desk":true}));
	let current = Observation::new(None, None);
	report.observe(&session, &current);
	assert_eq!(report.rows(true).1, json!({"room/work":true,"rooms":true}));
	report.observe(&room, &current);
	assert_eq!(report.rows(true).1, json!({"bot/desk":true,"bots":true}));

	// An existing room still depends on the session that manages it.
	report.observe(&session, &prepare);
	let (rows, offers) = report.rows(true);
	assert_eq!(rows["room/work"]["status"], "waiting");
	assert_eq!(rows["room/work"]["needs"], json!(["session/desk"]));
	assert_eq!(offers, json!({"session/desk":true}));

	// If a whole chain is skipped, the operator can still follow it
	// back to the first failure without an empty blocked row.
	report.block(&Step::Owner, "Shared session unavailable.".into());
	report.skip(&session, &Step::Owner);
	report.skip(&room, &session);
	report.skip(&Step::Agent("desk".into()), &session);
	let (rows, offers) = report.rows(true);
	assert_eq!(rows["room/work"]["needs"], json!(["session/desk"]));
	assert_eq!(rows["session/desk"]["needs"], json!(["owner"]));
	assert_eq!(offers, json!({}));
	Ok(())
}

#[test]
fn only_independent_repairs_are_offered_when_a_prerequisite_needs_work() {
	let cfg: Baseline = serde_json::from_value(json!({
		"owner": "pat",
		"rooms": [{"name":"work","policy":"private","members":["desk"]}],
		"bots": {
			"desk": {"state":"running","harness":"pi","permission":"full"},
			"other": {"state":"running","harness":"pi","permission":"full"}
		}
	}))
	.unwrap();
	let schedule = cfg.schedule(&Scope::All).unwrap();
	let mut plan: Plan = schedule
		.steps
		.iter()
		.map(|entry| (entry.clone(), Observation::new(None, None)))
		.collect();
	let project = |plan: &Plan| {
		let mut report = Report::default();
		report.target(&cfg, schedule.dependencies.clone()).unwrap();
		for (key, obs) in plan {
			report.observe(key, obs);
		}
		report.rows(true)
	};
	let change = |c| Observation::new(None, Some(c));
	plan.insert(
		Step::Room("work".into()),
		change(Change::Manage {
			policy: RoomPolicy::Private,
			source: Management::Create,
		}),
	);
	plan.insert(Step::Seat("desk".into(), "work".into()), change(Change::Seat));
	plan.insert(Step::Agent("other".into()), change(Change::Start));
	assert_eq!(
		project(&plan).1,
		json!({"rooms":true,"room/work":true,"bot/other":true})
	);
	let (rows, _) = project(&plan);
	assert_eq!(rows["bot/desk"]["needs"], json!(["room/work"]));
	assert_eq!(rows["bot/desk"]["messages"], json!(["#work: Grant membership"]));
	plan.remove(&Step::Room("work".into()));
	let (partial, _) = project(&plan);
	assert_eq!(partial["bot/desk"]["status"], "unchecked");
	assert_eq!(partial["bot/desk"]["needs"], json!([]));
	assert_eq!(project(&plan).1, json!({"bot/other":true}));
	plan.insert(Step::Room("work".into()), Observation::new(None, None));
	assert_eq!(
		project(&plan).1,
		json!({"bots":true,"bot/desk":true,"bot/other":true,"memberships":true,"seat/desk/work":true})
	);
	for key in [Step::Session("desk".into()), Step::Seat("desk".into(), "work".into())] {
		let check = plan.remove(&key).unwrap();
		let (rows, offers) = project(&plan);
		assert_eq!(rows["bot/desk"]["status"], "unchecked");
		assert_eq!(offers, json!({"bot/other":true}));
		plan.insert(key, check);
	}
}

#[test]
fn removal_is_visible_but_never_offered_to_the_operator() -> Result<()> {
	let cfg: Baseline = serde_json::from_value(json!({
		"owner":"pat", "bots":{"old":{"state":"removed"}}
	}))?;
	let mut report = Report::default();
	let schedule = cfg.schedule(&Scope::All)?;
	assert_eq!(schedule.steps, [Step::Owner]);
	let removals = report.managed.retirements(&cfg, &Scope::All);
	assert_eq!(removals.len(), 1);
	assert!(report.managed.retirements(&cfg, &Scope::Bots).is_empty());
	assert!(Scope::parse("remove/old").is_err());
	assert!(!Scope::All.host_allows(&Step::Remove("old".into())));
	report.target(&cfg, schedule.dependencies)?;
	report.observe(
		&Step::Owner,
		&Observation::new(None, Some(Change::Register("pat".into()))),
	);
	let name = removals[0].clone();
	report.pending_removal(name.clone(), vec!["Host approval required".into()]);
	let view = report.view("preview", Publication::Review);
	assert_eq!(view["ok"], true);
	assert_eq!(view["converged"], false);
	assert_eq!(view["offers"], json!({"owner": true}));
	assert_eq!(view["conditions"]["remove/old"]["status"], "pending");
	assert_eq!(view["summary"], "Changes are waiting for approval.");
	assert!(view.get("confirm").is_none() && view.get("execution").is_none());
	report.removal(name.clone(), Err("Removal is incomplete".into()));
	let view = report.view("preview", Publication::Review);
	assert_eq!(view["ok"], false);
	assert_eq!(view["converged"], false);
	assert_eq!(view["offers"], json!({"owner": true}));
	assert_eq!(view["conditions"]["remove/old"]["status"], "failed");
	let failure = view["failure"].as_str().unwrap();
	assert!(failure.contains("configure --release old"));
	assert!(failure.contains("configure --remove old"));
	assert!(!report.blocks_execution());
	report.observe(&Step::Owner, &Observation::new(None, None));
	// With nothing else to do, the summary names what only the host can do.
	report.pending_removal(name.clone(), vec!["Host approval required".into()]);
	let view = report.view("preview", Publication::Review);
	assert_eq!(view["summary"], "Changes are waiting for the host administrator.");
	report.removal(name, Ok(()));
	assert!(report.converged());
	let view = report.view("verified", Publication::Review);
	assert_eq!(view["conditions"]["remove/old"]["status"], "current");
	assert_eq!(view["offers"], json!({}));
	report.block(&Step::Owner, "owner failed".into());
	assert!(report.blocks_execution());
	let mut report = Report::default();
	report.observe(&Step::Owner, &Observation::new(None, None));
	report.observe(
		&Step::Stop("desk".into()),
		&Observation::new(Some("desk".into()), Some(Change::Stop)),
	);
	assert_eq!(
		report.view("stop", Publication::Review)["summary"],
		"Changes are waiting for the host administrator."
	);
	// A check or change that stopped says so, and blames a resource only when one failed.
	report.block(&Step::Deployment, "Approval withdrawn".into());
	assert_eq!(
		report.view("stopped", Publication::Closed)["summary"],
		"The last check or change stopped."
	);
	report.block(&Step::Owner, "owner failed".into());
	assert_eq!(
		report.view("failed", Publication::Closed)["summary"],
		"Some resources need attention."
	);
	Ok(())
}
