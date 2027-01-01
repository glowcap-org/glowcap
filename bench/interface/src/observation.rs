//! The Tasks Watcher's response, including a refusal after partial decoding.
use crate::{peer::Pair, workflow::Client};
use glowcap::Argument;

const NOTICES: usize = 32;
pub struct Reading(Vec<u8>, Argument, bool, bool, Vec<String>);

pub fn reply(refuse: bool) -> Argument {
	let notices = (0..NOTICES)
		.map(|index| {
			if refuse && index == NOTICES - 1 {
				Argument::String("changed".into())
			} else {
				Argument::Symbol("changed".into())
			}
		})
		.collect();
	Argument::Tagged {
		tag: "access:observation".into(),
		value: vec![
			Argument::Bytes(vec![7; 56]),
			Argument::Void,
			false.into(),
			true.into(),
			Argument::List(notices),
		],
	}
}

#[cfg(feature = "raw-client")]
fn decode(reply: Argument) -> Option<Reading> {
	let Argument::Tagged { tag, value } = reply else {
		return None;
	};
	if tag != "access:observation" || value.len() != 5 {
		return None;
	}
	let mut fields = value.into_iter();
	let Argument::Bytes(cursor) = fields.next()? else {
		return None;
	};
	if cursor.len() != 56 {
		return None;
	}
	let description = fields.next()?;
	let Argument::Boolean(reset) = fields.next()? else {
		return None;
	};
	let Argument::Boolean(changed) = fields.next()? else {
		return None;
	};
	let Argument::List(values) = fields.next()? else {
		return None;
	};
	// The record and its five fields consume six steps of the decoder budget.
	if values.len() > 65536 - 6 {
		return None;
	}
	let mut notices = Vec::with_capacity(values.len());
	for value in values {
		let Argument::Symbol(name) = value else { return None };
		notices.push(name);
	}
	Some(Reading(cursor, description, reset, changed, notices))
}

pub async fn poll(pair: &Pair, client: Client) -> Option<Reading> {
	let session = &pair.connection.client;
	match client {
		#[cfg(feature = "raw-client")]
		Client::Raw => decode(
			session
				.send(&pair.target, "poll", &[])
				.with_owned_outcome()
				.await
				.unwrap(),
		),
		#[cfg(feature = "generated-client")]
		Client::Generated => {
			use crate::creation::{Error, LoamObservation, receiver_poll};
			match receiver_poll(session, &pair.target, None).unwrap().await {
				Ok(LoamObservation(cursor, description, reset, changed, notices)) => {
					Some(Reading(cursor, description, reset, changed, notices))
				}
				Err(Error::InvalidReply) => None,
				Err(error) => panic!("unexpected poll failure: {error:?}"),
			}
		}
	}
}

pub fn check(value: &Option<Reading>, refused: bool) {
	if refused {
		assert!(value.is_none());
		return;
	}
	let Reading(cursor, description, reset, changed, notices) = value.as_ref().unwrap();
	assert_eq!(cursor, &[7; 56]);
	assert!(matches!(description, Argument::Void) && !reset && *changed);
	assert_eq!(notices, &["changed"; NOTICES]);
}
