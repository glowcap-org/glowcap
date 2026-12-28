//! Which direct conversations a bot may leave to keep room in its session's
//! workspace. A workspace holds a fixed number of conversations and every
//! direct conversation takes one, so a bot that never left one would have its
//! session refuse each new member once enough had written to it.
use super::{Base, ConversationId};
use rooms_application::content::session::workspace::{Conversation, MAX_CONVERSATIONS};

/// How many conversations a bot keeps free in its session's workspace.
pub const DIRECT_ROOM: usize = 16;

/// The direct conversations of a workspace with fewer than [`DIRECT_ROOM`]
/// conversations free, at the revision that held them.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Crowded {
	/// The ones this side already closed, which reach no one.
	pub closed: Vec<ConversationId>,
	pub open: Vec<ConversationId>,
	pub base: Base,
}

/// The direct conversations of `rows` when they leave too little room.
pub fn crowded(rows: &[Conversation], base: Base) -> Option<Crowded> {
	if rows.len() + DIRECT_ROOM <= MAX_CONVERSATIONS {
		return None;
	}
	let (mut closed, mut open) = (Vec::new(), Vec::new());
	for row in rows {
		if let Conversation::Direct(direct) = row
			&& let Some(id) = direct.id.text().as_str()
		{
			if direct.closed { &mut closed } else { &mut open }.push(ConversationId::new(id));
		}
	}
	Some(Crowded { closed, open, base })
}

#[cfg(test)]
mod tests {
	use super::*;
	use rooms_application::content::session::workspace::Intent;
	use serde_json::{Value, json};

	fn key(slot: usize) -> String {
		format!("{slot:016x}{:016x}", 1)
	}

	/// `count` direct conversations, the even ones closed.
	fn rows(count: usize) -> Intent {
		let rows: Vec<Value> = (0..count)
			.map(|n| {
				let closed = n % 2 == 0;
				json!({"kind":"direct","id":format!("c{n}"),"directory":"d","peer":"Ann",
					"access":(if closed { Value::Null } else { key(1000 + n).into() }),
					"introduction":{"access":key(1),"name":key(2),"callback":key(4),
						"registration":format!("r{n}"),"opening":"o"},
					"closed":closed,"draft":""})
			})
			.collect();
		let directory = json!({"id":"d","access":key(1),"name":key(2),"source":key(3),"inbox":key(5),"home":true,
			"nick":"bot","nickAllocation":"exact","standing":null});
		Intent::decode(
			&json!({"version":1,"directories":[directory],"conversations":rows,"invitations":[],"active":null,
				"standing":"","ignored":[],"keepHistory":false,"connection":"fastest",
				"archive":null,"archiveControl":null,"operators":[],"peering":[]})
			.to_string(),
		)
		.unwrap()
	}

	#[test]
	fn a_workspace_is_crowded_once_fewer_than_the_kept_room_is_free() {
		let roomy = rows(MAX_CONVERSATIONS - DIRECT_ROOM);
		assert_eq!(crowded(roomy.conversations.as_slice(), Base(1)), None);
		let tight = rows(MAX_CONVERSATIONS - DIRECT_ROOM + 1);
		let found = crowded(tight.conversations.as_slice(), Base(7)).unwrap();
		assert_eq!(found.base, Base(7));
		assert_eq!(
			found.closed.len() + found.open.len(),
			tight.conversations.as_slice().len()
		);
		assert_eq!(found.closed[0], ConversationId::new("c0"));
		assert_eq!(found.open[0], ConversationId::new("c1"));
	}
}
