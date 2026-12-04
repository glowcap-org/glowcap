//! Automatic gestures fence their selected rows, not unrelated supervisor work.
//! Configuration replacements retain a whole-intent fence. These are scalar views.
//! Actual admission and retained authority remain in the managed owner.
use crate::session::{
	checkpoint::commands::Command,
	command::{Effect, Route},
};
use alloc::string::String;
use serde::Deserialize;
use serde_json::Value;

fn row<'a>(intent: &'a Value, collection: &str, id: &str) -> Option<&'a Value> {
	intent[collection].as_array()?.iter().find(|row| row["id"] == id)
}
/// The ids of the directory rows that carry the home mark.
fn homes(intent: &Value) -> Option<alloc::vec::Vec<&Value>> {
	let rows = intent["directories"].as_array()?;
	Some(
		rows.iter()
			.filter(|row| row["home"] == true)
			.map(|row| &row["id"])
			.collect(),
	)
}
fn same_row(before: &Value, after: &Value, collection: &str, id: Option<&String>) -> bool {
	same_row_except(before, after, collection, id, &[])
}
/// A conversation's receiving callback and its posted-line receipts are written
/// by supervisors while a gesture is being admitted, and its drafts by the
/// composer. None of them changes which authority a gesture exercises, so a
/// conflict caused by one of them re-prepares instead of refusing the gesture.
/// A draft save fences the draft it writes, so a competing edit from another
/// viewer is refused rather than overwritten, and leaves the row's other
/// drafts to their own saves.
const CONVERSATION_STATE: [&str; 4] = ["inbox", "lines", "draft", "threadDrafts"];
const OWN_DRAFT_STATE: [&str; 3] = ["inbox", "lines", "threadDrafts"];
/// Whether a draft save for `word`, or for the conversation itself when it
/// names no thread, writes over the same row and the same draft.
fn same_draft(before: &Value, after: &Value, id: Option<&String>, word: Option<&String>) -> bool {
	let Some(word) = word else {
		return same_conversation_except(before, after, id, &OWN_DRAFT_STATE);
	};
	let draft = |intent: &Value| {
		let drafts = row(intent, "conversations", id?)?["threadDrafts"].as_array()?;
		drafts
			.iter()
			.find(|kept| kept["word"] == **word)
			.map(|kept| kept["draft"].clone())
	};
	same_conversation(before, after, id) && draft(before) == draft(after)
}
/// Directory supervision writes the registration, its granted nickname and the
/// connection's inbox as connections come and go. A gesture that selects a
/// directory acts through its access and source, so that churn re-prepares the
/// gesture. The person's own choices on the row still fence it.
const DIRECTORY_SUPERVISED: [&str; 3] = ["name", "assignedNick", "inbox"];
fn same_conversation(before: &Value, after: &Value, id: Option<&String>) -> bool {
	same_conversation_except(before, after, id, &CONVERSATION_STATE)
}
fn same_conversation_except(before: &Value, after: &Value, id: Option<&String>, ignored: &[&str]) -> bool {
	same_row_except(before, after, "conversations", id, ignored)
}
fn same_row_except(before: &Value, after: &Value, collection: &str, id: Option<&String>, ignored: &[&str]) -> bool {
	let Some(id) = id else { return false };
	let (Some(Value::Object(before)), Some(Value::Object(after))) =
		(row(before, collection, id), row(after, collection, id))
	else {
		return false;
	};
	let kept = |key: &&String| !ignored.contains(&key.as_str());
	before
		.keys()
		.chain(after.keys())
		.filter(kept)
		.all(|key| before.get(key) == after.get(key))
}
/// Selecting a conversation exercises no authority. The exact row must still be
/// the conversation the person chose. Membership churn underneath it is not a
/// reason to refuse.
fn same_conversation_identity(before: &Value, after: &Value, id: Option<&String>) -> bool {
	let Some(id) = id else { return false };
	let (Some(before), Some(after)) = (row(before, "conversations", id), row(after, "conversations", id)) else {
		return false;
	};
	["id", "kind", "directory", "source"]
		.into_iter()
		.all(|key| before[key] == after[key])
}
/// An invitation gives away the held room entrance. Its renewed seat or draft
/// changes none of the authority selected by `ArgumentTarget::SelectedRoom`.
fn same_room_entrance(before: &Value, after: &Value, id: Option<&String>) -> bool {
	let Some(id) = id else { return false };
	let (Some(original), Some(current)) = (row(before, "conversations", id), row(after, "conversations", id)) else {
		return false;
	};
	original["kind"] == "room"
		&& !original["access"].is_null()
		&& ["kind", "directory", "source", "access"]
			.into_iter()
			.all(|key| original[key] == current[key])
}
/// Moderator issuance, unregistration and policy change select only the room's
/// held manager (`RoomTarget::Control` in dispatch). Membership supervision
/// rewrites the seat, subject and files whenever it realizes the room again, as
/// it does after the entry link rotates. That work leaves the manager alone, so
/// it re-prepares rather than refusing the gesture.
fn same_room_manager(before: &Value, after: &Value, id: Option<&String>) -> bool {
	let Some(id) = id else { return false };
	let (Some(before), Some(after)) = (row(before, "conversations", id), row(after, "conversations", id)) else {
		return false;
	};
	!before["control"].is_null()
		&& ["id", "kind", "directory", "control"]
			.into_iter()
			.all(|key| before[key] == after[key])
}
/// Manager recovery fences the selected operator and the witnessed room's
/// admission facts. Supervision and drafts leave them alone.
fn same_manager_recovery(before: &Value, after: &Value, args: &[String]) -> bool {
	let [operator, witness] = args else { return false };
	let Ok(operator) = serde_json::from_str::<Value>(operator) else {
		return false;
	};
	let Ok(witness) = serde_json::from_str::<Value>(witness) else {
		return false;
	};
	let Some(id) = witness["id"].as_str() else { return false };
	let held = |intent: &Value| {
		intent["operators"]
			.as_array()
			.is_some_and(|rows| rows.contains(&operator))
	};
	let (Some(original), Some(current)) = (row(before, "conversations", id), row(after, "conversations", id)) else {
		return false;
	};
	held(before)
		&& held(after)
		&& original["control"].is_null()
		&& [
			"id",
			"directory",
			"source",
			"seat",
			"access",
			"accepted",
			"publicEntry",
			"publication",
			"control",
		]
		.into_iter()
		.all(|key| original[key] == current[key] && (key == "control" || original[key] == witness[key]))
}
/// `Directory::same_contact` over two directory rows a terminal front read.
/// A row that does not decode is no proof of the same contact.
pub fn same_directory_contact(before: &Value, after: &Value) -> bool {
	use crate::content::session::workspace::Directory;
	let decode = |row: &Value| Directory::deserialize(row).ok();
	matches!((decode(before), decode(after)), (Some(before), Some(after)) if before.same_contact(&after))
}
fn same_operations(before: &Value, after: &Value, args: &[String]) -> bool {
	let Some(coordinate) = args.first().and_then(|raw| serde_json::from_str::<Value>(raw).ok()) else {
		return false;
	};
	let Some(kind) = args.get(1) else { return false };
	let Some(original) = operation_row(before, &coordinate, kind) else {
		return false;
	};
	operation_row(after, &coordinate, kind) == Some(original)
}
fn operation_row<'a>(intent: &'a Value, coordinate: &Value, kind: &str) -> Option<&'a Value> {
	intent["operations"]
		.as_array()?
		.iter()
		.find(|row| row["handle"] == *coordinate && row["kind"] == kind)
}
pub fn unchanged(name: &str, args: &[String], before: &Value, after: &Value) -> bool {
	use Command::*;
	let Some(route) = Route::parse(name) else { return false };
	match route {
		Route::Effect(Effect::Operations) => same_operations(before, after, args),
		Route::Effect(Effect::RecoverRoomManager) => same_manager_recovery(before, after, args),
		Route::Effect(Effect::Operator) => {
			let Some(key) = args.first().and_then(|raw| serde_json::from_str::<Value>(raw).ok()) else {
				return false;
			};
			[before, after]
				.into_iter()
				.all(|intent| intent["operators"].as_array().is_some_and(|rows| rows.contains(&key)))
		}
		Route::Checkpoint(StartDirect) => {
			let Some(id) = args.first() else { return false };
			let (Some(original), Some(current)) = (row(before, "directories", id), row(after, "directories", id))
			else {
				return false;
			};
			same_directory_contact(original, current)
		}
		Route::Checkpoint(Select) => same_conversation_identity(before, after, args.first()),
		Route::Checkpoint(SetDraft) => same_draft(before, after, args.first(), args.get(2)),
		// These gestures write a workspace setting, without selecting a room or
		// directory capability. Supervision cannot change that choice. Retention
		// also fences the erasure that must finish before another choice is made.
		Route::Checkpoint(ChooseHistoryRetention) => {
			before["keepHistory"].is_boolean()
				&& before["keepHistory"] == after["keepHistory"]
				&& before["historyErasure"] == after["historyErasure"]
		}
		Route::Checkpoint(SetStanding) => before["standing"].is_string() && before["standing"] == after["standing"],
		Route::Checkpoint(ChooseConnection) => {
			before["connection"].is_string() && before["connection"] == after["connection"]
		}
		Route::Checkpoint(ChooseHomeDirectory) => homes(before).is_some() && homes(before) == homes(after),
		Route::Checkpoint(SetIgnoredNames | SetIgnoredName) => {
			before["ignored"].is_array() && before["ignored"] == after["ignored"]
		}
		Route::Checkpoint(
			CloseDirect | LeaveConversation | SetRoomProfile | DeclareBot | SetRoomAudience | SetRoomStanding
			| DropRoomModerator | DropRoomManager | SubmitRoomBridgeForm,
		)
		| Route::Effect(
			Effect::Say
			| Effect::SetRoomSubject
			| Effect::ApplyRoomProfile
			| Effect::SetRoomAway
			| Effect::RetireRoomMembership
			| Effect::KickRoomMember
			| Effect::DirectReady
			| Effect::OfferDirectInbox
			| Effect::EditLine
			| Effect::WithdrawLine
			| Effect::RevokeManagedRoomAuthority,
		)
		| Route::Result(crate::session::checkpoint::commands::results::Command::EnsureRoomLink) => {
			same_conversation(before, after, args.first())
		}
		Route::Effect(Effect::IssueRoomModerator | Effect::UnregisterManagedRoom | Effect::SetManagedRoomPolicy) => {
			same_room_manager(before, after, args.first())
		}
		Route::Checkpoint(JoinRoom) => same_row(before, after, "conversations", args.first()),
		Route::Checkpoint(JoinDirectory | SetDirectoryNick | ChooseDirectoryNickname | SetDirectoryStanding)
		| Route::Effect(Effect::EnterRoom)
		| Route::Result(crate::session::checkpoint::commands::results::Command::OpenManagedRoom) => {
			same_row_except(before, after, "directories", args.first(), &DIRECTORY_SUPERVISED)
		}
		Route::Checkpoint(AcceptInvitation | DismissInvitation) => same_row(before, after, "invitations", args.first()),
		Route::Effect(Effect::OfferRoom) => {
			same_room_entrance(before, after, args.first()) && same_conversation(before, after, args.get(1))
		}
		Route::Checkpoint(SetEffectiveStanding) => {
			let Some(id) = args.first() else { return false };
			let Some(original) = row(before, "conversations", id) else {
				return false;
			};
			if !same_conversation(before, after, Some(id)) {
				return false;
			}
			// An explicit room setting, including empty, owns this write. Facts
			// inherited from other scopes cannot refuse a change to that setting.
			if !original["standing"].is_null() {
				return true;
			}
			let Some(directory) = original["directory"].as_str() else {
				return false;
			};
			let (Some(original), Some(current)) = (
				row(before, "directories", directory),
				row(after, "directories", directory),
			) else {
				return false;
			};
			if !["id", "access", "source", "standing"]
				.into_iter()
				.all(|key| original[key] == current[key])
			{
				return false;
			}
			!original["standing"].is_null() || before["standing"] == after["standing"]
		}
		// Other commands replace workspace-wide configuration or consume several
		// selections. Keep their complete original intent rather than guessing a
		// partial footprint from argument strings.
		_ => before == after,
	}
}

#[cfg(test)]
mod tests {
	use super::unchanged;
	use alloc::{string::String, vec};
	use serde_json::{Value, json};

	fn workspace(row: Value) -> Value {
		json!({ "conversations": [row], "directories": [], "invitations": [] })
	}
	fn direct() -> Value {
		json!({
			"kind": "direct", "id": "ada", "directory": "home", "peer": "ada",
			"source": [1, 1], "access": [2, 1], "closed": false, "draft": ""
		})
	}
	fn with(mut row: Value, key: &str, value: Value) -> Value {
		row[key] = value;
		row
	}
	fn args() -> vec::Vec<String> {
		vec!["ada".into()]
	}

	#[test]
	fn room_offers_keep_the_entrance_and_recipient_through_seat_renewal() {
		let room = json!({"id":"plans","kind":"room","directory":"home","source":"source","access":"entrance"});
		let before = json!({"conversations":[room, direct()]});
		let args = vec!["plans".into(), "ada".into()];
		let mut after = before.clone();
		after["conversations"][0]["seat"] = json!("renewed");
		assert!(unchanged("offerRoom", &args, &before, &after));
		for (row, field) in [
			(0, "access"),
			(0, "source"),
			(0, "directory"),
			(1, "access"),
			(1, "source"),
		] {
			let mut replaced = after.clone();
			replaced["conversations"][row][field] = json!("other");
			assert!(!unchanged("offerRoom", &args, &before, &replaced));
		}
	}

	#[test]
	fn workspace_settings_fence_their_choice_without_fencing_room_startup() {
		let before = json!({
			"keepHistory": false, "standing": "", "connection": "relay", "ignored": [],
			"conversations": [{"id":"room", "inbox":null}]
		});
		let mut after = before.clone();
		after["conversations"][0]["inbox"] = json!("callback");
		for (name, field, changed) in [
			("chooseHistoryRetention", "keepHistory", json!(true)),
			("setStanding", "standing", json!("away")),
			("chooseConnection", "connection", json!("webrtc")),
			("setIgnoredNames", "ignored", json!(["ada"])),
			("setIgnoredName", "ignored", json!(["ada"])),
		] {
			assert!(unchanged(name, &args(), &before, &after), "{name}");
			let mut competing = after.clone();
			competing[field] = changed;
			assert!(!unchanged(name, &args(), &before, &competing), "{name}");
		}
		after["historyErasure"] = json!("original-erasure");
		assert!(!unchanged("chooseHistoryRetention", &args(), &before, &after));
		assert!(!unchanged("replaceOperationsBundle", &args(), &before, &after));
	}

	#[test]
	fn a_home_choice_fences_the_home_mark_alone() {
		let row = |id: &str, home: bool| json!({"id": id, "home": home, "assignedNick": ""});
		let before = json!({"directories": [row("a", true), row("b", false)]});
		let mut supervised = before.clone();
		supervised["directories"][1]["assignedNick"] = json!("cam+1");
		assert!(unchanged("chooseHomeDirectory", &args(), &before, &supervised));
		let moved = json!({"directories": [row("a", false), row("b", true)]});
		assert!(!unchanged("chooseHomeDirectory", &args(), &before, &moved));
	}

	#[test]
	fn room_manager_gestures_survive_realization_but_not_a_new_manager() {
		let room = json!({
			"kind": "room", "id": "lobby", "directory": "home", "name": "lobby",
			"access": "k1g1", "seat": "k2g1", "subject": "k3g1", "files": "k4g1",
			"control": "k5g1", "reconnect": "requested", "standing": null, "draft": ""
		});
		let before = workspace(room.clone());
		let realized = with(
			with(with(room.clone(), "seat", json!("k6g1")), "subject", json!("k7g1")),
			"files",
			json!("k8g1"),
		);
		let relinked = with(realized, "access", json!("k9g1"));
		let args = vec![String::from("lobby")];
		for name in ["issueRoomModerator", "unregisterManagedRoom", "setManagedRoomPolicy"] {
			assert!(unchanged(name, &args, &before, &workspace(relinked.clone())), "{name}");
			assert!(!unchanged(
				name,
				&args,
				&before,
				&workspace(with(room.clone(), "control", json!("k5g2")))
			));
			assert!(!unchanged(
				name,
				&args,
				&workspace(with(room.clone(), "control", Value::Null)),
				&before
			));
		}
		// Revocation names the authority it ends, so it keeps the whole room fence.
		assert!(!unchanged(
			"revokeManagedRoomAuthority",
			&args,
			&before,
			&workspace(relinked)
		));
	}

	#[test]
	fn operations_fence_exact_custody_across_supervisor_churn() {
		let before = json!({ "operations": [{"kind":"ircGateway", "handle":{"role":"operations", "key":"original"}}],
			"operators":["operator"], "conversations":[] });
		let args = vec![r#"{"role":"operations","key":"original"}"#.into(), "ircGateway".into()];
		let mut after = before.clone();
		after["conversations"] = json!([{"id":"room", "seat":"fresh", "draft":"typing"}]);
		assert!(unchanged("operations", &args, &before, &after));
		assert!(unchanged("operator", &[r#""operator""#.into()], &before, &after));
		after["operations"][0]["handle"]["key"] = json!("replacement");
		assert!(!unchanged("operations", &args, &before, &after));
		after["operators"] = json!([]);
		assert!(!unchanged("operator", &[r#""operator""#.into()], &before, &after));
	}

	#[test]
	fn supervisor_state_never_refuses_a_conversation_gesture() {
		let before = workspace(direct());
		let installed = with(direct(), "inbox", json!([3, 1]));
		let installed = with(installed, "lines", json!([{ "id": 7, "handle": [4, 1] }]));
		for name in ["select", "setDraft", "say", "editLine", "closeDirect"] {
			assert!(
				unchanged(name, &args(), &before, &workspace(installed.clone())),
				"{name}"
			);
		}
		let typed = workspace(with(installed, "draft", json!("typing")));
		for name in ["select", "say", "editLine", "closeDirect"] {
			assert!(unchanged(name, &args(), &before, &typed), "{name}");
		}
		assert!(
			!unchanged("setDraft", &args(), &before, &typed),
			"a competing draft is refused"
		);
	}

	#[test]
	fn a_draft_save_is_fenced_on_its_own_draft_and_no_other() {
		let word = "0123456789abcdef0123456789abcdef";
		let thread: vec::Vec<String> = vec!["ada".into(), "text".into(), word.into()];
		let before = workspace(direct());
		let in_thread =
			|text: &str| workspace(with(direct(), "threadDrafts", json!([{ "word": word, "draft": text }])));
		let typed = workspace(with(direct(), "draft", json!("typing")));
		assert!(unchanged("setDraft", &args(), &before, &in_thread("elsewhere")));
		assert!(unchanged("setDraft", &thread, &before, &typed));
		assert!(unchanged("say", &args(), &before, &in_thread("elsewhere")));
		assert!(
			!unchanged("setDraft", &thread, &in_thread("mine"), &in_thread("theirs")),
			"a competing thread draft is refused"
		);
	}

	#[test]
	fn directory_gestures_survive_supervision_but_not_a_new_choice() {
		let before = json!({
			"conversations": [],
			"directories": [{"id":"ada", "access":[1, 1], "source":[2, 1], "home":false, "nick":"cam",
				"nickAllocation":"automatic", "standing":null}],
		});
		let mut supervised = before.clone();
		supervised["directories"][0]["name"] = json!([3, 1]);
		supervised["directories"][0]["assignedNick"] = json!("cam+1");
		supervised["directories"][0]["inbox"] = json!([4, 1]);
		let names = [
			"enterRoom",
			"openManagedRoom",
			"chooseDirectoryNickname",
			"setDirectoryStanding",
		];
		for name in names {
			assert!(unchanged(name, &args(), &before, &supervised), "{name}");
		}
		for (field, value) in [
			("access", json!([1, 2])),
			("source", json!([2, 2])),
			("nick", json!("dee")),
		] {
			let mut chosen = supervised.clone();
			chosen["directories"][0][field] = value;
			for name in names {
				assert!(!unchanged(name, &args(), &before, &chosen), "{name} after {field}");
			}
		}
		let retired = json!({ "conversations": [], "directories": [] });
		for name in names {
			assert!(!unchanged(name, &args(), &before, &retired), "{name}");
		}
	}

	#[test]
	fn effective_standing_fences_only_the_owner_it_writes() {
		let before = json!({
			"standing": "workspace",
			"directories": [{"id":"home", "standing":"directory", "name":[9,1]}],
			"conversations": [{"kind":"room", "id":"ada", "directory":"home", "standing":""}]
		});
		let mut after = before.clone();
		after["standing"] = json!("changed elsewhere");
		after["directories"][0]["name"] = json!([9, 2]);
		assert!(unchanged("setEffectiveStanding", &args(), &before, &after));
		after["conversations"][0]["standing"] = json!("competing room choice");
		assert!(!unchanged("setEffectiveStanding", &args(), &before, &after));

		let mut before = before;
		before["conversations"][0]["standing"] = Value::Null;
		let mut after = before.clone();
		after["directories"][0]["name"] = json!([9, 2]);
		assert!(unchanged("setEffectiveStanding", &args(), &before, &after));
		after["directories"][0]["standing"] = json!("competing directory choice");
		assert!(!unchanged("setEffectiveStanding", &args(), &before, &after));

		before["directories"][0]["standing"] = Value::Null;
		let mut after = before.clone();
		after["standing"] = json!("competing workspace choice");
		assert!(!unchanged("setEffectiveStanding", &args(), &before, &after));
	}

	#[test]
	fn selection_ignores_route_replacement_but_authority_does_not() {
		let before = workspace(direct());
		let after = workspace(with(direct(), "access", json!([2, 2])));
		assert!(unchanged("select", &args(), &before, &after));
		assert!(!unchanged("setDraft", &args(), &before, &after));
		assert!(!unchanged("say", &args(), &before, &after));
		assert!(!unchanged("closeDirect", &args(), &before, &after));
	}

	#[test]
	fn a_replaced_or_retired_conversation_refuses_every_gesture() {
		let before = workspace(direct());
		let replaced = workspace(with(direct(), "source", json!([1, 2])));
		let retired = json!({ "conversations": [], "directories": [], "invitations": [] });
		for name in ["select", "setDraft", "say"] {
			assert!(!unchanged(name, &args(), &before, &replaced), "{name}");
			assert!(!unchanged(name, &args(), &before, &retired), "{name}");
		}
	}
}
