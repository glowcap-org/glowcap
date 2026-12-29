//! Bounded operator action grammar, shared by session dispatchers.
use super::effect::{Argument, Mutation, Reply};
use crate::{
	room::{authority, stewardship::Kind},
	server::operations::operator::{read_chosen, read_revoke_link, verbs},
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
		(authority::ISSUE_MANAGER, [name]) => (action.into(), vec![text(name)]),
		_ => return Err(invalid()),
	};
	let reply = match verb.as_str() {
		authority::GIVE_STEWARD | authority::ISSUE_MANAGER => Reply::Stewardship,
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
	fn an_issued_link_answers_its_row_and_a_removal_names_the_row_chosen() {
		let garden = [String::from("Garden")];
		let sent = mutation(authority::ISSUE_MANAGER, &garden).unwrap();
		assert_eq!(
			(sent.verb.as_str(), sent.args),
			(authority::ISSUE_MANAGER, wire(&garden))
		);
		assert!(matches!(sent.reply, Reply::Stewardship));
		assert!(mutation(authority::ISSUE_MANAGER, &[]).is_err());
		// By name alone, these would act on whatever stands there now.
		for action in [
			"revokeModerator",
			authority::REVOKE_MANAGER,
			authority::FORGET_ROOM,
			"removeRoom",
		] {
			assert!(mutation(action, &garden).is_err(), "{action}");
		}
		let chosen = ["stewardships", r#"[["Garden","a.1","empty"]]"#].map(String::from);
		let sent = mutation("retireChosen", &chosen).unwrap();
		assert_eq!((sent.args, sent.reply), (wire(&chosen), Reply::RetireBatch));
		assert!(mutation("retireChosen", &["trouble", r#"[["1"]]"#].map(String::from)).is_err());
	}
}
