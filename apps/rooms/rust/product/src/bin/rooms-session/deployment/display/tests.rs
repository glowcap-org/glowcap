use super::*;
use serde_json::json;

fn render(report: &Value) -> String {
	let mut out = Vec::new();
	write(&mut out, report, Path::new("/srv/pat's rooms"), Some("/run/a lock"), 40).unwrap();
	String::from_utf8(out).unwrap()
}

#[test]
fn plan_keeps_different_grants_and_groups_shared_work() {
	let report = json!({
		"summary":"Changes are waiting for approval.",
		"target":{"bots":{"desk":{"nickname":"scout","permission":"full","harness":"pi"}}},
		"conditions":{
			"owner":{"status":"current"},
			"room/work":{"status":"unknown","messages":["Check the room before trying again."]},
			"room/elsewhere":{"status":"unchecked"},
			"bot/desk":{"status":"pending","messages":["Invite to #work","Start bot"],"needs":["room/work"]},
			"bot/helper":{"status":"pending","messages":["Invite to #other","Start bot"]},
			"stop/old":{"status":"pending","messages":["Keep data"]}
		},
		"admissionDirectories":{"work":"private-path"}
	});
	let text = render(&report);
	assert!(text.lines().all(|l| l.len() <= 40), "{text}");
	assert!(text.contains("scout [key desk] (pi, full mode)"));
	assert!(text.contains("Requires #work"));
	assert!(text.contains("Invite to #work") && text.contains("Invite to #other"));
	assert_eq!(text.matches("Start bot").count(), 1);
	assert!(text.contains("For all 2 bots"));
	assert!(text.find("Outcome unknown").unwrap() < text.find("Bots to stop").unwrap());
	assert!(!text.contains("elsewhere") && !text.contains("private-path"));
}

#[test]
fn show_the_manager_session_by_nickname_and_selectable_key() {
	let text = render(&json!({
		"summary":"Changes are waiting for approval.",
		"target":{"bots":{"desk":{"nickname":"scout"}}},
		"conditions":{
			"session/desk":{"status":"pending","messages":["Prepare the bot session"]},
			"room/work":{"status":"pending","needs":["session/desk"]}
		}
	}));
	assert!(text.contains("Session for scout (session/desk)"));
	assert!(text.contains("Requires Session for scout"));
	assert!(text.contains("Prepare the bot session"));
}

#[test]
fn status_shows_age_and_failure_even_when_a_plan_is_pending() {
	let mut report: Value = serde_json::from_str(include_str!(
		"../../../../../../../test/ui/operations/deployment/sample.json"
	))
	.unwrap();
	report["updated"] = json!(0);
	let text = render(&report);
	assert!(text.contains("Last controller report"));
	assert!(text.contains("Shared session pat (current)"));
	assert!(text.contains("pat receives directory diagnostics"));
	assert!(text.contains("pat operates scout"));
	assert!(text.contains("Room managers"));
	assert!(text.contains("#desk (private, unknown)"));
	assert!(text.contains("Waiting for prerequisites (3)"));
	assert!(text.contains("scout joins #desk"));
	assert!(!text.contains("Waiting to join #desk"));
	assert!(text.contains("Room creation unconfirmed."));
	assert!(!text.contains("Grant membership"));
	assert!(text.contains("Requires #desk"));
}

#[test]
fn current_rooms_and_bots_still_show_their_access() {
	let mut report: Value = serde_json::from_str(include_str!(
		"../../../../../../../test/ui/operations/deployment/sample.json"
	))
	.unwrap();

	for row in report["conditions"].as_object_mut().unwrap().values_mut() {
		row["status"] = json!("current");
		row["messages"] = json!([]);
		row["needs"] = json!([]);
	}
	let text = render(&report);
	assert!(text.contains("#desk (private, current)"));
	assert!(text.contains("Current bots (1)"));
	assert!(text.contains("local/example") && text.contains("high"));
	assert!(
		text.contains("scout [key desk]")
			&& text
				.split_whitespace()
				.collect::<Vec<_>>()
				.join(" ")
				.contains("project desk")
	);
	assert!(text.contains("Member of #desk"));
	assert!(text.contains("Current access (2)"));
}

#[test]
fn reset_instructions_keep_the_complete_confirmation() {
	let summary = format!("Reset preview\nConfirm with --reset --confirm {}", "a".repeat(64));
	assert_eq!(render(&json!({"summary":summary})), format!("{summary}\n"));
}

#[test]
fn summarize_a_whole_bot_but_keep_standalone_membership_repairs() {
	let mut report = json!({
		"summary":"Changes are waiting for approval.",
		"target":{"bots":{"desk":{"nickname":"scout"}}},
		"conditions":{
			"session/desk":{"status":"pending","messages":["Prepare the bot session"]},
			"seat/desk/work":{"status":"pending","access":"scout joins #work","needs":["session/desk"]},
			"bot/desk":{"status":"pending","rooms":["work"],"needs":[],"messages":["Prepare the bot session","#work: Grant membership","Start bot"]},
			"control/desk/@shared":{"status":"pending","access":"pat operates scout","needs":["bot/desk"]}
		}
	});
	let plan = render(&report);
	assert_eq!(plan.matches("Prepare the bot session").count(), 1);
	assert_eq!(plan.matches("#work").count(), 1);
	assert!(plan.contains("Requires scout"));
	assert!(plan.contains("2 pending, 0 current"));
	report["updated"] = json!(0);
	let status = render(&report);
	assert!(status.contains("Waiting to join #work"));
	assert!(!status.contains("scout joins #work"));
	report["conditions"]["bot/desk"]["status"] = json!("unchecked");
	let partial = render(&report);
	assert!(partial.contains("scout joins #work"));
	assert!(partial.contains("Requires Session for scout"));
}

#[test]
fn removal_distinguishes_an_absent_bot_from_one_awaiting_the_host() {
	let report = json!({
		"conditions":{
			"remove/old":{"status":"failed","messages":["Run configure --remove old"]},
			"remove/gone":{"status":"current"}
		}
	});
	let text = render(&report);
	assert!(text.contains("Needs attention (1)\n  Bot old\n    Run configure --remove old"));
	assert!(text.contains("Confirmed absent (1)\n  Bot gone"));
}

#[test]
fn the_command_that_applies_a_plan_can_be_pasted_as_printed() {
	let shown = render(
		&json!({"summary":"Review pending changes.", "node":"room/my room", "confirm":"abc", "conditions":{"owner":{"status":"pending"}}}),
	);
	assert!(shown.contains(
		r"glowcap apps rooms deployment configure --dir '/srv/pat'\''s rooms' --maintenance-lock '/run/a lock' --node 'room/my room' --apply --confirm abc"
	));
	// A lock named from where configure ran still opens from another directory.
	assert_eq!(
		placed(Path::new("a lock")),
		quoted(&std::env::current_dir().unwrap().join("a lock").to_string_lossy())
	);
}
