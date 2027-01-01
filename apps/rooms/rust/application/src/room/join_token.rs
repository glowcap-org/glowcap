//! The token a join through a room entrance carries, and the calls that name
//! it. A room's entrance takes `subscribe(name, inbox, join, ...)` and its own
//! `leave(join)`. A directory takes `subscribePublication(publication, name,
//! inbox, join)` and `leavePublication(publication, join)` for the room it
//! lists under that publication. The joining client chooses the token, unique
//! to that join attempt, and the room keeps it with the seat the join takes.
//! A leave ends that seat only while the seat is still the one that join
//! took. A later join on the same connection replaces the seat and its token,
//! so a stale leave answers `not-room-member` and the seat a later join took
//! stays. Every room table and directory reads these calls here.
use super::{ArgumentView, attachment::AttachmentArgument};
use alloc::string::String;

/// The longest join token a room keeps, in bytes.
pub const MAX_JOIN_TOKEN_BYTES: usize = 64;

/// One join's token: nonempty text of at most `MAX_JOIN_TOKEN_BYTES`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct JoinToken(String);

impl JoinToken {
	pub fn new(token: &str) -> Option<Self> {
		(!token.is_empty() && token.len() <= MAX_JOIN_TOKEN_BYTES).then(|| Self(token.into()))
	}
	pub fn as_str(&self) -> &str {
		&self.0
	}
}

/// What `subscribe` takes, read from its arguments. `rest` holds what follows
/// the join token, which only a Rooms room admits (its name voucher).
pub struct Subscription<'a, A: AttachmentArgument> {
	pub nick: &'a str,
	pub inbox: &'a A::Capability,
	pub join: JoinToken,
	pub rest: &'a [A],
}

/// The shape every room states when `subscribe` is malformed.
pub const SUBSCRIBE_SHAPE: &str = "subscribe needs a name, an inbox capability, and a join token";

/// Read `subscribe(name, inbox, join, ...rest)`. The name carries no
/// capability, because it is text.
pub fn subscription<A: AttachmentArgument>(args: &[A]) -> Option<Subscription<'_, A>> {
	let [nick, inbox, join, rest @ ..] = args else {
		return None;
	};
	Some(Subscription {
		nick: nick.text()?,
		inbox: inbox.capability()?,
		join: JoinToken::new(join.text()?)?,
		rest,
	})
}

/// The shape every room states when an entrance's `leave` is malformed.
pub const LEAVE_SHAPE: &str = "an entrance's leave takes the join token of the seat it ends";

/// Read the entrance's `leave(join)`.
pub fn entrance_leave<A: ArgumentView>(args: &[A]) -> Option<JoinToken> {
	let [join] = args else {
		return None;
	};
	JoinToken::new(join.text()?)
}

/// The shape a directory states when `leavePublication` is malformed.
pub const LEAVE_PUBLICATION_SHAPE: &str = "leavePublication takes a publication and the join token of the seat it ends";

/// Read a directory's `leavePublication(publication, join)`: the publication
/// the join named, and its token.
pub fn publication_leave<A: ArgumentView>(args: &[A]) -> Option<(&str, JoinToken)> {
	let [publication, join] = args else {
		return None;
	};
	Some((publication.text()?, JoinToken::new(join.text()?)?))
}

/// The leave that ends the seat a join call takes, for a join sent as
/// `verb`: the leave's verb, and which of the join's own arguments it carries,
/// in order. A join through a room's entrance is left there by its token. A
/// join a directory took by publication is left at that directory by the
/// same publication and token. No other call is a join.
pub fn leave_of_join(verb: &str) -> Option<(&'static str, &'static [usize])> {
	use crate::protocol_data::{LEAVE, LEAVE_PUBLICATION, SUBSCRIBE, SUBSCRIBE_PUBLICATION};
	match verb {
		SUBSCRIBE => Some((LEAVE, &[2])),
		SUBSCRIBE_PUBLICATION => Some((LEAVE_PUBLICATION, &[0, 3])),
		_ => None,
	}
}

#[cfg(test)]
mod tests {
	use super::*;
	use crate::room::test_value::Value;

	#[test]
	fn a_join_token_is_nonempty_bounded_text() {
		assert!(JoinToken::new("").is_none());
		assert!(JoinToken::new(&"a".repeat(MAX_JOIN_TOKEN_BYTES)).is_some());
		assert!(JoinToken::new(&"a".repeat(MAX_JOIN_TOKEN_BYTES + 1)).is_none());
		assert!(entrance_leave(&[Value::Text("join".into())]).is_some());
		assert!(entrance_leave::<Value>(&[]).is_none());
		assert!(entrance_leave(&[Value::Text("join".into()), Value::Text("more".into())]).is_none());
		assert!(publication_leave(&[Value::Text("publication".into()), Value::Text("join".into())]).is_some());
		assert!(publication_leave(&[Value::Text("join".into())]).is_none());
	}

	#[test]
	fn a_joins_leave_carries_the_token_it_sent_and_the_publication_it_named() {
		use crate::protocol_data::{LEAVE, LEAVE_PUBLICATION, SUBSCRIBE, SUBSCRIBE_PUBLICATION};
		let room = ["name", "inbox", "join", "voucher"];
		let (verb, carried) = leave_of_join(SUBSCRIBE).unwrap();
		assert_eq!(
			(verb, carried.iter().map(|at| room[*at]).collect::<alloc::vec::Vec<_>>()),
			(LEAVE, alloc::vec!["join"])
		);
		let directory = ["publication", "name", "inbox", "join"];
		let (verb, carried) = leave_of_join(SUBSCRIBE_PUBLICATION).unwrap();
		assert_eq!(
			(
				verb,
				carried.iter().map(|at| directory[*at]).collect::<alloc::vec::Vec<_>>()
			),
			(LEAVE_PUBLICATION, alloc::vec!["publication", "join"])
		);
		assert!(leave_of_join("register").is_none());
	}
}
