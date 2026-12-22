//! `session access`: hand out and manage access to a running session from a
//! terminal. The running session does the work over its control socket: it
//! issues with its own management control and keeps each access's control
//! under the id `list` shows. An attached page manages the controls it holds.
//! The issue and share-management commands return their links in the result.
use super::{Failure, Options, operation, request};
use rooms_application::content::session::workspace::Entry;
use rooms_services::session::{attached::Lifecycle, control::rights};
use serde_json::{Value, json};

/// What the operator asked for, checked before the session is asked.
enum Action {
	Issue {
		id: Option<String>,
		label: String,
		rights: String,
		allow: Vec<String>,
	},
	List,
	Change {
		id: String,
		change: Lifecycle,
	},
	RevokeEntry {
		id: String,
		entry: Entry,
	},
	Forget(String),
	Share(String),
}

impl Action {
	fn read(options: &Options) -> Result<Self, Failure> {
		let allowed: &[&str] = match options.verb.as_str() {
			"access-issue" => &["id", "label", "rights", "allow"],
			"access-list" => &[],
			"access-revoke" => &["id", "if-entry"],
			"access-pause" | "access-resume" | "access-forget" | "access-share-management" => &["id"],
			_ => return Err(Failure::invalid("unknown access command")),
		};
		if let Some(key) = options.named.keys().find(|key| !allowed.contains(&key.as_str())) {
			return Err(Failure::invalid(format!("{} does not take --{key}", options.verb)));
		}
		if !options.arguments.is_empty() {
			return Err(Failure::invalid(format!(
				"{} takes no positional arguments",
				options.verb
			)));
		}
		let single = |key: &str| -> Result<String, Failure> {
			match options.values(key).as_slice() {
				[value] if !value.is_empty() => Ok(value.clone()),
				[] => Err(Failure::invalid(format!("--{key} is required"))),
				_ => Err(Failure::invalid(format!("--{key} needs one value"))),
			}
		};
		let change = |change| {
			Ok::<_, Failure>(Self::Change {
				id: single("id")?,
				change,
			})
		};
		match options.verb.as_str() {
			"access-issue" => {
				let rights_name = single("rights")?;
				let allow = options.values("allow");
				rights(&rights_name, &allow).map_err(Failure::invalid)?;
				let id = match options.values("id").as_slice() {
					[] => None,
					_ => Some(single("id")?),
				};
				Ok(Self::Issue {
					id,
					label: single("label")?,
					rights: rights_name,
					allow,
				})
			}
			"access-list" => Ok(Self::List),
			"access-pause" => change(Lifecycle::Pause),
			"access-resume" => change(Lifecycle::Resume),
			"access-revoke" if options.named.contains_key("if-entry") => {
				let invalid = || Failure::invalid("--if-entry requires SLOT:GENERATION from session access list");
				let value = single("if-entry")?;
				let (slot, generation) = value.split_once(':').ok_or_else(invalid)?;
				if !slot.bytes().chain(generation.bytes()).all(|b| b.is_ascii_digit()) {
					return Err(invalid());
				}
				let entry = Entry {
					slot: slot.parse().map_err(|_| invalid())?,
					generation: generation.parse().map_err(|_| invalid())?,
				};
				Ok(Self::RevokeEntry {
					id: single("id")?,
					entry,
				})
			}
			"access-revoke" => change(Lifecycle::Revoke),
			"access-share-management" => Ok(Self::Share(single("id")?)),
			_ => Ok(Self::Forget(single("id")?)),
		}
	}

	fn body(self) -> Result<Value, Failure> {
		Ok(match self {
			Self::Issue {
				id,
				label,
				rights,
				allow,
			} => {
				let id = match id {
					Some(id) => id,
					None => operation()?,
				};
				json!({"verb": "access-issue", "id": id, "label": label, "rights": rights, "allow": allow})
			}
			Self::List => json!({"verb": "access-list"}),
			Self::Change { id, change } => json!({"verb": "access-change", "id": id, "change": change}),
			Self::RevokeEntry { id, entry } => json!({"verb":"access-revoke-entry","id":id,"entry":entry}),
			Self::Forget(id) => json!({"verb": "access-forget", "id": id}),
			Self::Share(id) => json!({"verb": "access-share", "id": id}),
		})
	}
}

pub async fn run(options: &Options) -> Result<Value, Failure> {
	let body = Action::read(options)?.body()?;
	request(&options.state, body).await
}

#[cfg(test)]
mod tests {
	use super::*;
	use rooms_application::content::permissions::Permission;

	fn request(verb: &str, named: Value) -> Options {
		serde_json::from_value(json!({"verb": verb, "state": "/s", "named": named, "arguments": []})).unwrap()
	}

	fn allow(names: &[&str]) -> Vec<String> {
		names.iter().map(|name| (*name).to_owned()).collect()
	}

	#[test]
	fn rights_names_map_to_the_application_presets_and_nothing_else() {
		let observer = rights("observer", &[]).unwrap();
		assert_eq!(observer.permissions(), [Permission::ObserveWorkspace]);
		let collaborator = rights("collaborator", &[]).unwrap();
		assert!(collaborator.permissions().contains(&Permission::InteractWorkspace));
		assert!(!collaborator.permissions().contains(&Permission::ManageCustody));
		assert!(!collaborator.permissions().contains(&Permission::ReadFile));
		let administrator = rights("administrator", &[]).unwrap();
		assert!(administrator.permissions().contains(&Permission::InteractWorkspace));
		assert!(administrator.permissions().contains(&Permission::ManageCustody));
		for refused in ["Observer", "admin", "none", "", "observer,collaborator", " observer"] {
			assert!(rights(refused, &[]).is_err(), "{refused:?}");
		}
	}

	#[test]
	fn allow_adds_each_toggle_no_preset_decides_by_its_wire_name() {
		let bot = rights("collaborator", &allow(&["readFile"])).unwrap();
		assert_eq!(
			bot.permissions(),
			[
				Permission::ReadFile,
				Permission::ObserveWorkspace,
				Permission::InteractWorkspace
			]
		);
		let every = rights("observer", &allow(&["history", "readFile", "readArchive"])).unwrap();
		for toggle in [Permission::History, Permission::ReadFile, Permission::ReadArchive] {
			assert!(every.permissions().contains(&toggle), "{toggle:?}");
		}
		let administrator = rights("administrator", &allow(&["readArchive"])).unwrap();
		assert!(administrator.permissions().contains(&Permission::ManageCustody));
		assert!(administrator.permissions().contains(&Permission::ReadArchive));
	}

	#[test]
	fn allow_refuses_a_name_it_does_not_take_and_names_the_ones_it_does() {
		// Unknown, a different form, not supported by the session, decided by
		// a preset's group, and empty.
		for refused in [
			"readfile",
			"ReadFile",
			"files",
			"post",
			"interactWorkspace",
			"manageCustody",
			"",
		] {
			let said = rights("collaborator", &allow(&[refused])).unwrap_err();
			assert_eq!(
				said, "--allow takes one of history, readFile, readArchive",
				"{refused:?}"
			);
		}
		let twice = rights("collaborator", &allow(&["readFile", "history", "readFile"])).unwrap_err();
		assert_eq!(twice, "--allow names readFile more than once");
	}

	#[test]
	fn a_command_is_checked_before_the_session_is_asked() {
		let issue = Action::read(&request(
			"access-issue",
			json!({"label": ["bot"], "rights": ["observer"]}),
		))
		.and_then(Action::body)
		.unwrap();
		assert_eq!(issue["rights"], "observer");
		assert_eq!(issue["allow"], json!([]));
		assert_eq!(issue["id"].as_str().map(str::len), Some(32));
		let bot = Action::read(&request(
			"access-issue",
			json!({"label": ["bot"], "rights": ["collaborator"], "allow": ["readFile"]}),
		))
		.and_then(Action::body)
		.unwrap();
		assert_eq!(bot["allow"], json!(["readFile"]));
		let again = Action::read(&request(
			"access-issue",
			json!({"id": ["a1"], "label": ["bot"], "rights": ["observer"]}),
		))
		.and_then(Action::body)
		.unwrap();
		assert_eq!(again["id"], "a1", "an issue to finish did not keep its id");
		let revoke = Action::read(&request("access-revoke", json!({"id": ["r1"]})))
			.and_then(Action::body)
			.unwrap();
		assert_eq!(revoke, json!({"verb": "access-change", "id": "r1", "change": "revoke"}));
		let guarded = Action::read(&request("access-revoke", json!({"id":["r1"],"if-entry":["3:8"]})))
			.and_then(Action::body)
			.unwrap();
		assert_eq!(
			guarded,
			json!({"verb":"access-revoke-entry","id":"r1","entry":{"slot":3,"generation":8}})
		);
		for entry in [
			"",
			"1",
			"x:1",
			"1:+1",
			"1:2:3",
			"4294967296:1",
			"1:18446744073709551616",
		] {
			assert!(Action::read(&request("access-revoke", json!({"id":["r1"],"if-entry":[entry]}))).is_err());
		}
		let share = Action::read(&request("access-share-management", json!({"id": ["s1"]})))
			.and_then(Action::body)
			.unwrap();
		assert_eq!(share, json!({"verb": "access-share", "id": "s1"}));
		for (verb, named) in [
			("access-issue", json!({"label": ["bot"]})),
			("access-issue", json!({"rights": ["observer"]})),
			("access-issue", json!({"label": [""], "rights": ["observer"]})),
			("access-issue", json!({"label": ["a", "b"], "rights": ["observer"]})),
			("access-issue", json!({"label": ["a"], "rights": ["owner"]})),
			(
				"access-issue",
				json!({"label": ["a"], "rights": ["collaborator"], "allow": ["post"]}),
			),
			("access-list", json!({"allow": ["readFile"]})),
			(
				"access-issue",
				json!({"id": [""], "label": ["a"], "rights": ["observer"]}),
			),
			("access-list", json!({"id": ["x"]})),
			("access-pause", json!({})),
			("access-pause", json!({"name": ["x"]})),
			("access-revoke", json!({"id": ["x"], "label": ["y"]})),
			("access-forget", json!({})),
			("access-share-management", json!({})),
			("access-share-management", json!({"id": ["x"], "rights": ["observer"]})),
			("access-unknown", json!({})),
		] {
			assert!(Action::read(&request(verb, named.clone())).is_err(), "{verb} {named}");
		}
	}
}
