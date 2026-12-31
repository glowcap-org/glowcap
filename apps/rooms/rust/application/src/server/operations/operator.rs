//! The Rooms operator: the server-wide inventories a holder reads in
//! bounded pages under one revision, the search that cuts them server-side,
//! and the acts each row offers. The policy names every act exactly. The
//! adapter performs it and answers what changed.
pub mod deployment;
pub mod filter;
pub mod inventory;
pub mod page;
pub mod revision;
pub mod rows;
pub mod view;

use crate::{
	fields::List,
	room::{ArgumentView, ListArgument},
};
use alloc::{
	string::{String, ToString},
	vec::Vec,
};
pub use filter::Filter;

/// Rows one page carries.
pub const MAX_PAGE: u64 = 32;
/// A search, in characters.
pub const MAX_QUERY: usize = 128;
/// Rows one retire batch acts on. The operator's client asks again for what
/// remains, so this bounds one turn and keeps a long sweep interruptible.
pub const MAX_RETIRE_BATCH: u64 = 256;

/// Members one room row names before `membersMore`.
pub const MAX_MEMBERS_PER_ROOM: usize = MAX_PAGE as usize;

/// The inventories, in the order a whole snapshot answers them.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Category {
	Stewardships,
	Links,
	Registrations,
	Sessions,
	Rooms,
	References,
	Trouble,
}

const CATEGORIES: [Category; 7] = [
	Category::Stewardships,
	Category::Links,
	Category::Registrations,
	Category::Sessions,
	Category::Rooms,
	Category::References,
	Category::Trouble,
];

impl Category {
	pub fn parse(name: &str) -> Option<Self> {
		CATEGORIES.into_iter().find(|category| category.name() == name)
	}
	pub const fn name(self) -> &'static str {
		match self {
			Self::Stewardships => "stewardships",
			Self::Links => "links",
			Self::Registrations => "registrations",
			Self::Sessions => "sessions",
			Self::Rooms => "rooms",
			Self::References => "references",
			Self::Trouble => "trouble",
		}
	}
}

/// The kinds of retained reference, in reading order.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum ReferenceKind {
	Membership,
	ForeignRoom,
	PendingPeering,
	Registration,
	OfferedInbox,
	Signaling,
	SignalExchange,
}

pub const REFERENCE_KINDS: [ReferenceKind; 7] = [
	ReferenceKind::Membership,
	ReferenceKind::ForeignRoom,
	ReferenceKind::PendingPeering,
	ReferenceKind::Registration,
	ReferenceKind::OfferedInbox,
	ReferenceKind::Signaling,
	ReferenceKind::SignalExchange,
];

impl ReferenceKind {
	pub fn parse(name: &str) -> Option<Self> {
		REFERENCE_KINDS.into_iter().find(|kind| kind.name() == name)
	}
	pub const fn name(self) -> &'static str {
		match self {
			Self::Membership => "membership",
			Self::ForeignRoom => "foreign-room",
			Self::PendingPeering => "pending-peering",
			Self::Registration => "registration",
			Self::OfferedInbox => "offered-inbox",
			Self::Signaling => "signaling",
			Self::SignalExchange => "signal-exchange",
		}
	}
}

/// What `resetOperatorScope` may reset.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ResetScope {
	Links,
	Registrations,
	Sessions,
	Rooms,
	Runtime,
	All,
}

impl ResetScope {
	pub fn parse(name: &str) -> Option<Self> {
		Some(match name {
			"links" => Self::Links,
			"registrations" => Self::Registrations,
			"sessions" => Self::Sessions,
			"rooms" => Self::Rooms,
			"runtime" => Self::Runtime,
			"all" => Self::All,
			_ => return None,
		})
	}
}

/// A snapshot ask, read from the wire: the first page of every category, or
/// one category's page after a cursor.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum SnapshotAsk {
	Whole {
		query: String,
		filter: Filter,
	},
	Page {
		category: Category,
		/// The place the page starts after, or none for the first page.
		after: Option<page::Key>,
		limit: u64,
		query: String,
		filter: Filter,
	},
}

/// Why an operator ask is refused. `Display` is the exact line the holder
/// reads.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Invalid {
	/// The arguments miss the verb's shape, which the caller names.
	Shape(String),
	/// `operatorSnapshot`'s whole-inventory search is not one text.
	SnapshotSearch,
	/// `operatorSnapshot`'s filter is not one.
	SnapshotFilter,
	/// `operatorSnapshot`'s cursor is not a cursor.
	SnapshotCursor,
	/// `operatorSnapshot`'s limit is out of range.
	SnapshotRange,
	/// `operatorSnapshot`'s category is unknown.
	SnapshotCategory,
	/// `operatorSnapshot`'s query is over the limit.
	SnapshotQueryLength,
	/// `operatorRetireMatching`'s category is unknown.
	RetireCategory,
	/// `operatorRetireMatching`'s query is over the limit.
	RetireQueryLength,
	/// `operatorRetireMatching`'s batch limit is out of range.
	RetireLimit,
	/// `operatorRetireMatching`'s filter is not one, or narrows other lists
	/// where nothing narrows this one.
	RetireFilter,
}

impl core::fmt::Display for Invalid {
	fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
		match self {
			Self::Shape(shape) => f.write_str(shape),
			Self::SnapshotSearch => f.write_str("operatorSnapshot takes one optional search"),
			Self::SnapshotFilter => f.write_str("operatorSnapshot filter is invalid"),
			Self::SnapshotCursor => f.write_str("operatorSnapshot cursor is invalid"),
			Self::SnapshotRange => f.write_str("operatorSnapshot limit is out of range"),
			Self::SnapshotCategory => f.write_str("operatorSnapshot category is unknown"),
			Self::SnapshotQueryLength => f.write_str("operatorSnapshot query is too long"),
			Self::RetireCategory => f.write_str("operatorRetireMatching category is unknown"),
			Self::RetireQueryLength => f.write_str("operatorRetireMatching query is too long"),
			Self::RetireLimit => f.write_str("operatorRetireMatching batch limit is out of range"),
			Self::RetireFilter => f.write_str("operatorRetireMatching filter is invalid"),
		}
	}
}

impl core::error::Error for Invalid {}

impl From<Invalid> for String {
	fn from(invalid: Invalid) -> Self {
		invalid.to_string()
	}
}

/// The filter an ask carries, or one that narrows nothing.
fn filter_of<A: ArgumentView>(text: Option<&A>) -> Option<Filter> {
	text.map_or_else(|| Some(Filter::default()), |text| Filter::parse(text.text()?))
}

/// Read `operatorSnapshot`'s arguments. Two or fewer name the whole
/// inventory. Three to five name one page.
pub fn read_snapshot<A: ListArgument>(args: &[A]) -> Result<SnapshotAsk, Invalid> {
	if args.len() <= 2 {
		let query = match args.first() {
			None => String::new(),
			Some(query) => query
				.text()
				.filter(|query| query.chars().count() <= MAX_QUERY)
				.ok_or(Invalid::SnapshotSearch)?
				.into(),
		};
		let filter = filter_of(args.get(1)).ok_or(Invalid::SnapshotFilter)?;
		return Ok(SnapshotAsk::Whole { query, filter });
	}
	let shape = "operatorSnapshot takes a category, cursor, limit, optional query, and optional filter";
	if args.len() > 5 {
		return Err(Invalid::Shape(shape.into()));
	}
	let (Some(category), Some(cursor), Some(limit)) = (args[0].text(), args[1].text(), args[2].integer()) else {
		return Err(Invalid::Shape(shape.into()));
	};
	let query = match args.get(3) {
		None => "",
		Some(query) => query.text().ok_or_else(|| Invalid::Shape(shape.into()))?,
	};
	// An empty cursor asks for the first page.
	let after = match cursor {
		"" => None,
		cursor => Some(page::Key::read(cursor).ok_or(Invalid::SnapshotCursor)?),
	};
	if limit < 1 || limit > i128::from(MAX_PAGE) {
		return Err(Invalid::SnapshotRange);
	}
	let category = Category::parse(category).ok_or(Invalid::SnapshotCategory)?;
	let filter = filter_of(args.get(4)).ok_or(Invalid::SnapshotFilter)?;
	if query.chars().count() > MAX_QUERY {
		return Err(Invalid::SnapshotQueryLength);
	}
	Ok(SnapshotAsk::Page {
		category,
		after,
		limit: limit as u64,
		query: query.into(),
		filter,
	})
}

/// A retire ask: everything matching `query` in `category`, `limit` rows
/// at a time.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RetireAsk {
	pub category: Category,
	pub query: String,
	pub limit: u64,
	pub filter: Filter,
}

pub fn read_retire<A: ArgumentView>(args: &[A]) -> Result<RetireAsk, Invalid> {
	let shape = "operatorRetireMatching takes a category, query, batch limit, and optional filter";
	if args.len() < 3 || args.len() > 4 {
		return Err(Invalid::Shape(shape.into()));
	}
	let (Some(category), Some(query), Some(limit)) = (args[0].text(), args[1].text(), args[2].integer()) else {
		return Err(Invalid::Shape(shape.into()));
	};
	let category = Category::parse(category).ok_or(Invalid::RetireCategory)?;
	if query.chars().count() > MAX_QUERY {
		return Err(Invalid::RetireQueryLength);
	}
	if limit < 1 || limit > i128::from(MAX_RETIRE_BATCH) {
		return Err(Invalid::RetireLimit);
	}
	// A filter for other lists would otherwise retire all of this one.
	let filter = filter_of(args.get(3))
		.filter(|filter| *filter == Filter::default() || !query.trim().is_empty() || filter.speaks_of(category))
		.ok_or(Invalid::RetireFilter)?;
	Ok(RetireAsk {
		category,
		query: query.into(),
		limit: limit as u64,
		filter,
	})
}

/// One text argument, exactly.
pub fn one_text<A: ArgumentView>(args: &[A], shape: &str) -> Result<String, Invalid> {
	let [value] = args else {
		return Err(Invalid::Shape(shape.into()));
	};
	value
		.text()
		.map(String::from)
		.ok_or_else(|| Invalid::Shape(shape.into()))
}

/// Two text arguments, exactly.
pub fn two_texts<A: ArgumentView>(args: &[A], shape: &str) -> Result<(String, String), Invalid> {
	let [first, second] = args else {
		return Err(Invalid::Shape(shape.into()));
	};
	match (first.text(), second.text()) {
		(Some(first), Some(second)) => Ok((first.into(), second.into())),
		_ => Err(Invalid::Shape(shape.into())),
	}
}

/// A room by name, and the version its row showed when the ask is only for
/// what that row showed.
fn named_as_shown<A: ArgumentView>(args: &[A], shape: &str) -> Result<(String, Option<String>), Invalid> {
	match args {
		[_, _] => two_texts(args, shape).map(|(name, version)| (name, Some(version))),
		_ => Ok((one_text(args, shape)?, None)),
	}
}

/// The room whose link to revoke, and the version its row showed. A name alone
/// revokes whichever link stands.
pub fn read_revoke_link<A: ArgumentView>(args: &[A]) -> Result<(String, Option<String>), Invalid> {
	named_as_shown(args, "revokeRoomLink takes one room name, and the version of its row")
}

/// The room to forget.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ForgetAsk {
	pub name: String,
	/// The version its row showed. A room that is no longer at it stays. A
	/// name alone forgets whatever is filed under it.
	pub version: Option<String>,
	/// Keep the room if somebody is in it.
	pub only_empty: bool,
}

pub fn read_forget<A: ArgumentView>(args: &[A]) -> Result<ForgetAsk, Invalid> {
	let shape = "forgetting a room takes one durable room name, and the version of its row";
	let (name, version) = named_as_shown(args, shape)?;
	Ok(ForgetAsk {
		name,
		version,
		only_empty: false,
	})
}

/// One row an operator chose, by what names it and no other row.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Chosen {
	Forget(ForgetAsk),
	Link {
		name: String,
		/// The version its row showed. A link made since stays.
		version: String,
	},
	Registration {
		nick: String,
		session: String,
	},
	Session(String),
	Room {
		id: String,
		only_empty: bool,
	},
	Reference(String),
}

/// What follows a room chosen while nobody was in it.
pub const ONLY_EMPTY: &str = filter::EMPTY;

impl Chosen {
	fn read(category: Category, row: List<String, 3>) -> Option<Self> {
		let mut row = row.0.into_iter();
		let (first, second, third) = (row.next()?, row.next(), row.next());
		Some(match (category, second, third) {
			(Category::Stewardships, Some(version), only) if only.as_deref().is_none_or(|only| only == ONLY_EMPTY) => {
				Self::Forget(ForgetAsk {
					name: first,
					version: Some(version),
					only_empty: only.is_some(),
				})
			}
			(Category::Rooms, only, None) if only.as_deref().is_none_or(|only| only == ONLY_EMPTY) => Self::Room {
				id: first,
				only_empty: only.is_some(),
			},
			(Category::Registrations, Some(session), None) => Self::Registration { nick: first, session },
			(Category::Links, Some(version), None) => Self::Link { name: first, version },
			(Category::Sessions, None, None) => Self::Session(first),
			(Category::References, None, None) => Self::Reference(first),
			_ => return None,
		})
	}
}

/// The rows an operator chose, at most a batch of them.
pub fn read_chosen<A: ArgumentView>(args: &[A]) -> Result<(Category, Vec<Chosen>), Invalid> {
	let shape = || {
		Invalid::Shape(alloc::format!(
			"operatorRetireChosen takes a category and 1 to {MAX_RETIRE_BATCH} of its rows"
		))
	};
	let [category, rows] = args else {
		return Err(shape());
	};
	let category = category
		.text()
		.and_then(Category::parse)
		.filter(|c| *c != Category::Trouble)
		.ok_or_else(shape)?;
	// Bound both dimensions while decoding, before collecting a caller's rows.
	let rows: List<List<String, 3>, { MAX_RETIRE_BATCH as usize }> =
		serde_json::from_str(rows.text().ok_or_else(shape)?).map_err(|_| shape())?;
	if rows.is_empty() {
		return Err(shape());
	}
	let chosen: Option<Vec<_>> = rows.0.into_iter().map(|row| Chosen::read(category, row)).collect();
	Ok((category, chosen.ok_or_else(shape)?))
}

/// The verbs, as the wire names them. Targets are ids and tokens the server
/// issued or durable room names, never display text. `giveSteward` answers a
/// room's current durable moderator authority and creates it when none has been
/// issued. `revokeSteward` rotates it, so copied links and live references from
/// the old generation both stop governing.
pub mod verbs {
	pub use crate::room::authority::{
		FORGET_ROOM, GIVE_STEWARD, ISSUE_MANAGER, REVOKE_MANAGER, REVOKE_ROOM_LINK, REVOKE_STEWARD, UNREGISTER_ROOM,
	};
	pub const SNAPSHOT: &str = "operatorSnapshot";
	pub const DEPLOYMENT: &str = "deploymentSnapshot";
	pub const REQUEST_DEPLOYMENT: &str = "requestDeployment";
	pub const RETIRE_MATCHING: &str = "operatorRetireMatching";
	pub const RETIRE_CHOSEN: &str = "operatorRetireChosen";
	/// Answers the inventory revision once it has moved past the one the
	/// caller holds, or nothing after the wait the operator keeps an ask.
	pub const CHANGED_SINCE: &str = "operatorChangedSince";
	/// Retires the exact link or moderator generation its publication token
	/// names. A delayed act cannot revoke a replacement, as a room name could.
	pub const REVOKE_ROOM_AUTHORITY: &str = "revokeRoomAuthority";
	pub const REVOKE_NICK: &str = "revokeNick";
	pub const DISCONNECT_SESSION: &str = "disconnectSession";
	pub const REMOVE_ROOM: &str = "removeOperatorRoom";
	pub const RELEASE_REFERENCE: &str = "releaseOperatorReference";
	pub const CLEAR_TROUBLE: &str = "clearOperatorTrouble";
	pub const RESET_SCOPE: &str = "resetOperatorScope";
	pub const GIVE_MANAGER: &str = "giveManager";
}

/// The categories a whole snapshot answers, each as its first page, in
/// order.
pub fn whole_pages(mut page: impl FnMut(Category) -> page::Page<rows::Row>) -> Vec<(Category, page::Page<rows::Row>)> {
	CATEGORIES
		.into_iter()
		.map(|category| (category, page(category)))
		.collect()
}

#[cfg(test)]
mod tests {
	use super::*;
	use crate::session::effect::Argument;
	use alloc::vec;

	fn text(value: &str) -> Argument {
		Argument::Text(value.into())
	}

	#[test]
	fn a_chosen_row_is_read_as_its_list_names_it() {
		let read = |category: &str, rows: &str| read_chosen(&[text(category), text(rows)]);
		let forget = |only_empty| {
			Chosen::Forget(ForgetAsk {
				name: "Garden".into(),
				version: Some("a.1".into()),
				only_empty,
			})
		};
		let (category, rows) = read("stewardships", r#"[["Garden","a.1"],["Garden","a.1","empty"]]"#).unwrap();
		assert_eq!(
			(category, rows),
			(Category::Stewardships, vec![forget(false), forget(true)])
		);
		let (_, rows) = read("rooms", r#"[["r1"],["r1","empty"]]"#).unwrap();
		let room = |only_empty| Chosen::Room {
			id: "r1".into(),
			only_empty,
		};
		assert_eq!(rows, vec![room(false), room(true)]);
		for (category, rows) in [
			("stewardships", r#"[["Garden"]]"#),
			("stewardships", r#"[["Garden","a.1","empty","extra"]]"#),
			("stewardships", r#"[["Garden","a.1","full"]]"#),
			("rooms", r#"[["r1","full"]]"#),
			("registrations", r#"[["amy"]]"#),
			("links", r#"[["Garden"]]"#),
			("links", "[[]]"),
			("links", "[]"),
			("links", "Garden"),
			("trouble", r#"[["1"]]"#),
		] {
			assert!(read(category, rows).is_err(), "{category} {rows}");
		}
		let many = |rows: usize| alloc::format!("[{}]", vec![r#"["a","1"]"#; rows].join(","));
		assert!(read("links", &many(MAX_RETIRE_BATCH as usize)).is_ok());
		assert!(read("links", &many(MAX_RETIRE_BATCH as usize + 1)).is_err());
	}

	#[test]
	fn a_filter_for_another_list_does_not_retire_all_of_this_one() {
		let read =
			|query: &str, filter: &str| read_retire(&[text("links"), text(query), Argument::Integer(4), text(filter)]);
		assert_eq!(read("", "rooms:-local"), Err(Invalid::RetireFilter));
		assert_eq!(read(" ", "rooms:-local"), Err(Invalid::RetireFilter));
		assert!(read("garden", "rooms:-local").is_ok());
		assert!(read("", "rooms:-local links:private").is_ok());
		assert!(read("", "").is_ok(), "an ask that narrows nothing says so plainly");
	}

	#[test]
	fn every_invalid_variant_displays_its_operator_line() {
		let lines = [
			(Invalid::Shape("shape line".into()), "shape line"),
			(Invalid::SnapshotSearch, "operatorSnapshot takes one optional search"),
			(Invalid::SnapshotFilter, "operatorSnapshot filter is invalid"),
			(Invalid::SnapshotCursor, "operatorSnapshot cursor is invalid"),
			(Invalid::SnapshotRange, "operatorSnapshot limit is out of range"),
			(Invalid::SnapshotCategory, "operatorSnapshot category is unknown"),
			(Invalid::SnapshotQueryLength, "operatorSnapshot query is too long"),
			(Invalid::RetireCategory, "operatorRetireMatching category is unknown"),
			(Invalid::RetireQueryLength, "operatorRetireMatching query is too long"),
			(
				Invalid::RetireLimit,
				"operatorRetireMatching batch limit is out of range",
			),
			(Invalid::RetireFilter, "operatorRetireMatching filter is invalid"),
		];
		for (invalid, line) in lines {
			assert_eq!(invalid.to_string(), line);
		}
	}
}
