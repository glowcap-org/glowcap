//! Bounded operator action grammar, shared by session dispatchers.
use super::effect::{Argument, Mutation, Reply};
use crate::{
	room::{authority, stewardship::Kind},
	server::operations::operator::{read_chosen, read_forget, read_revoke_link, verbs},
};
use alloc::{string::String, vec, vec::Vec};

#[derive(Clone, Copy, Debug)]
pub struct InvalidAction;

/// An operator mutation from the `operator` command, as the operator's own
/// verb and arguments.
pub fn mutation(action: &str, args: &[String]) -> Result<Mutation, InvalidAction> {
	if action == "retireMatching" {
		let [category, query, limit, rest @ ..] = args else {
			return Err(InvalidAction);
		};
		let limit = limit.parse::<i64>().map_err(|_| InvalidAction)?;
		let mut values = vec![category.clone().into(), query.clone().into(), Argument::Integer(limit)];
		values.extend(rest.iter().cloned().map(Into::into));
		crate::server::operations::operator::read_retire(&values).map_err(|_| InvalidAction)?;
		return Ok(Mutation {
			verb: crate::server::operations::operator::verbs::RETIRE_MATCHING.into(),
			args: values,
			reply: Reply::RetireBatch,
		});
	}
	if action == "retireChosen" {
		let args = wire(args);
		read_chosen(&args).map_err(|_| InvalidAction)?;
		return Ok(Mutation {
			verb: verbs::RETIRE_CHOSEN.into(),
			args,
			reply: Reply::RetireBatch,
		});
	}
	let invalid = || InvalidAction;
	let text = |value: &String| value.clone();
	let (verb, args): (String, Vec<String>) = match (action, args) {
		(verbs::REQUEST_DEPLOYMENT, [input])
			if crate::server::operations::operator::deployment::Request::parse(input).is_some() =>
		{
			(action.into(), vec![input.clone()])
		}
		(authority::REVOKE_ROOM_LINK, _) if read_revoke_link(&wire(args)).is_ok() => (action.into(), args.to_vec()),
		(verbs::REVOKE_ROOM_AUTHORITY, [kind, token]) if Kind::parse(kind).is_some() => {
			(action.into(), vec![text(kind), text(token)])
		}
		(verbs::REVOKE_NICK, [nick, session]) => (action.into(), vec![text(nick), text(session)]),
		(verbs::DISCONNECT_SESSION, [session]) => (action.into(), vec![text(session)]),
		("removeRoom", [room]) => (verbs::REMOVE_ROOM.into(), vec![text(room)]),
		("releaseReference", [reference]) => (verbs::RELEASE_REFERENCE.into(), vec![text(reference)]),
		("clearTrouble", []) => (verbs::CLEAR_TROUBLE.into(), Vec::new()),
		("reset", [scope])
			if matches!(
				scope.as_str(),
				"links" | "registrations" | "sessions" | "rooms" | "runtime" | "all"
			) =>
		{
			(verbs::RESET_SCOPE.into(), vec![text(scope)])
		}
		("giveModerator", [name]) => (authority::GIVE_STEWARD.into(), vec![text(name)]),
		("revokeModerator", [name]) => (authority::REVOKE_STEWARD.into(), vec![text(name)]),
		(authority::ISSUE_MANAGER, [name]) => (action.into(), vec![text(name)]),
		(authority::REVOKE_MANAGER, [name]) => (action.into(), vec![text(name)]),
		(authority::FORGET_ROOM, _) if read_forget(&wire(args)).is_ok() => (action.into(), args.to_vec()),
		_ => return Err(invalid()),
	};
	let reply = match verb.as_str() {
		authority::GIVE_STEWARD | authority::REVOKE_STEWARD | authority::ISSUE_MANAGER | authority::REVOKE_MANAGER => {
			Reply::Stewardship
		}
		_ => Reply::Acknowledgment,
	};
	Ok(Mutation {
		verb,
		args: wire(&args),
		reply,
	})
}

fn wire(args: &[String]) -> Vec<Argument> {
	args.iter().cloned().map(Into::into).collect()
}

#[cfg(test)]
mod tests {
	use super::*;
	#[test]
	fn the_retired_recovery_verb_is_not_an_operator_action() {
		assert!(mutation("giveManager", &[String::from("identity")]).is_err());
	}
	#[test]
	fn the_links_card_verbs_take_one_room_name_and_answer_the_row() {
		for verb in [
			authority::ISSUE_MANAGER,
			authority::REVOKE_MANAGER,
			authority::FORGET_ROOM,
		] {
			let sent = mutation(verb, &[String::from("Garden")]).unwrap();
			assert_eq!((sent.verb.as_str(), sent.args.len()), (verb, 1), "{verb}");
			assert!(mutation(verb, &[]).is_err(), "{verb} needs a name");
			assert_eq!(
				mutation(verb, &[String::from("a"), String::from("b")]).is_ok(),
				verb == authority::FORGET_ROOM,
				"only a forget also takes the version of its row"
			);
		}
		let chosen = ["stewardships", r#"[["Garden","a.1","empty"]]"#].map(String::from);
		let sent = mutation("retireChosen", &chosen).unwrap();
		assert_eq!((sent.args, sent.reply), (wire(&chosen), Reply::RetireBatch));
		assert!(mutation("retireChosen", &["trouble", r#"[["1"]]"#].map(String::from)).is_err());
		assert!(matches!(
			mutation(authority::FORGET_ROOM, &[String::from("Garden")])
				.unwrap()
				.reply,
			Reply::Acknowledgment
		));
		assert!(matches!(
			mutation(authority::ISSUE_MANAGER, &[String::from("Garden")])
				.unwrap()
				.reply,
			Reply::Stewardship
		));
	}
}
