//! What IRC calls the people in a bridged room, and the form it asks Rooms
//! to draw for one reader's own identity.
//!
//! A seat is a Rooms member who also holds an IRC identity. A foreign
//! member is somebody who has no Rooms membership at all. The words for both
//! are IRC's own and live here, because a Rooms server does not know what its
//! bridge is, and a browser that spelled them itself would have to be
//! rebuilt before a second bridge could say anything of its own.
use super::registration::Invalid as RegistrationInvalid;
use crate::bridge::{Action, Confirm, Field, Form, Leaf, SecretField, TextField, TextOptions, ToggleField, Tone};
use alloc::{
	format,
	string::{String, ToString},
	vec::Vec,
};

/// The attribution prefix an IRC-only member's roster name carries. A
/// roster key of `irc/bo` is a name in the room's namespace and `bo` a name
/// in IRC's. The prefix keeps the two apart, so a member on IRC cannot take
/// a Rooms member's name by picking it.
pub const PREFIX: &str = "irc/";
pub const FOREIGN_BADGE: &str = "IRC";
pub const FOREIGN_SAID: &str = "IRC only";

pub const LINK_ACTION: &str = "link";
pub const DISCONNECT_ACTION: &str = "disconnect";
pub const CANCEL_ACTION: &str = "cancel";
const CANCEL_LABEL: &str = "Cancel IRC link";
const NICK_FIELD: &str = "nick";
const REGISTERED_FIELD: &str = "registered";
const ACCOUNT_FIELD: &str = "account";
const PASSWORD_FIELD: &str = "password";

/// The server-owned lifecycle of one member's projection onto IRC. Link
/// states rather than words: IRC writes what its badge says and does not
/// get to invent a fifth thing a member can be.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Phase {
	Rooms,
	Connecting,
	Linked,
	Failed,
}

impl Phase {
	pub const fn wire(self) -> &'static str {
		match self {
			Self::Rooms => "rooms",
			Self::Connecting => "connecting",
			Self::Linked => "linked",
			Self::Failed => "failed",
		}
	}
	/// Whether the seat holds or is taking an IRC connection.
	pub const fn occupies(self) -> bool {
		matches!(self, Self::Connecting | Self::Linked)
	}
}

/// One member's projection as the room states it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct View {
	pub network: String,
	pub phase: Phase,
	pub nick: String,
}

/// What IRC calls one of its seats, and what it says about it: the badge
/// short and upper-case for a chip beside a name, the sentence naming the
/// network and the nick over there.
pub fn words(view: &View) -> (&'static str, String) {
	match view.phase {
		Phase::Rooms => ("ROOMS", "Rooms only".into()),
		Phase::Connecting => ("LINKING", format!("Linking {} as {}", view.network, view.nick)),
		Phase::Linked => ("LINKED", format!("Rooms + {} as {}", view.network, view.nick)),
		Phase::Failed => ("FAILED", format!("{} link failed as {}", view.network, view.nick)),
	}
}

/// Where a seat stands, in IRC's words, including where the connection
/// reaches when a bridge knows: a reader deciding whether to hand over a
/// password is owed the endpoint it will be handed to.
fn said(view: &View, origin: &str, tls: bool) -> String {
	let reaches = if origin.is_empty() {
		String::new()
	} else {
		format!(" The connection reaches {origin}.")
	};
	// A cleartext connection cannot carry a password safely, so the
	// registered-account login is not drawn on it. Say so, rather than leave
	// a reader looking for a field that was silently withheld.
	let login = if tls {
		String::new()
	} else {
		format!(
			" Logging in to a registered {} account needs an encrypted connection, so it is not offered here.",
			view.network
		)
	};
	let standing = match view.phase {
		Phase::Rooms => format!("Rooms only. You are not present on {}.", view.network),
		Phase::Connecting => format!("Connecting to {} as <{}>…", view.network, view.nick),
		Phase::Linked => format!("Rooms and {} are linked as <{}>.", view.network, view.nick),
		Phase::Failed => format!(
			"The {} link for <{}> failed. Retry it here or stay Rooms only.",
			view.network, view.nick
		),
	};
	format!("{standing}{reaches}{login}")
}

/// What pressing the commitment is called: a different act in each state
/// even though it is one verb underneath.
fn commit(view: &View) -> &'static str {
	match view.phase {
		Phase::Rooms => "Link to IRC",
		Phase::Failed => "Retry IRC link",
		Phase::Connecting | Phase::Linked => "Change IRC identity",
	}
}

/// What the server does with a password it is given.
const PASSWORD_KEPT: &str = "This directory can remember it until it restarts. Disconnecting from IRC forgets it.";

/// The form for this seat as it stands. `tls` decides whether the
/// registered-account login is drawn: over an encrypted path the nick sits
/// above a toggle that reveals an account and password. A cleartext
/// connection cannot carry a password safely, so those fields are not
/// drawn and `said` explains their absence. A member logged in to `account`
/// finds the login filled in but for its password, because the form replaces
/// the whole identity and one sent without it would log them out. `linking`
/// says a link the member can still cancel is being made.
pub fn identity_form(
	view: &View,
	linking: bool,
	account: Option<&str>,
	origin: &str,
	tls: bool,
) -> Result<Form, crate::bridge::Error> {
	let mut fields = alloc::vec![Field::Leaf(Leaf::Text(TextField::new(
		NICK_FIELD,
		"IRC nick",
		true,
		TextOptions {
			value: Some(&view.nick),
			..Default::default()
		},
	)?))];
	if tls {
		fields.push(Field::Toggle(ToggleField::new(
			REGISTERED_FIELD,
			"Log in to a registered IRC account",
			None,
			account.is_some(),
			alloc::vec![
				Leaf::Text(TextField::new(
					ACCOUNT_FIELD,
					"Account",
					true,
					TextOptions {
						value: account,
						..Default::default()
					},
				)?),
				Leaf::Secret(SecretField::new(PASSWORD_FIELD, "Password", true, Some(PASSWORD_KEPT))?),
			],
		)?));
	}
	let mut actions = alloc::vec::Vec::new();
	// Rooms only has nothing to leave. Cancelling takes nobody off IRC, so it
	// asks nothing. Cancelling the link a returning member's page began forgets
	// the remembered login, as disconnecting does.
	if linking {
		actions.push(Action::new(
			CANCEL_ACTION,
			CANCEL_LABEL,
			"Cancelling…",
			Tone::Quiet,
			false,
			None,
		)?);
	} else if view.phase != Phase::Rooms {
		let label = format!("Disconnect from {}", view.network);
		let say = format!("{label}? You will leave it and stay Rooms only until you link again.");
		actions.push(Action::new(
			DISCONNECT_ACTION,
			&label,
			"Disconnecting…",
			Tone::Quiet,
			true,
			Some(Confirm::new(&say, "Stay linked", &label)?),
		)?);
	}
	// The committing action comes last, as in every row of actions.
	actions.push(
		Action::new(LINK_ACTION, commit(view), "Linking to IRC…", Tone::Primary, true, None)?
			.stopped_by(CANCEL_ACTION, CANCEL_LABEL)?,
	);
	// One identity per network, shared by every channel on it: linking in
	// one room links in all of them.
	Form::new(
		&view.network,
		&format!("Your {} identity", view.network),
		&said(view, origin, tls),
		fields,
		actions,
	)
}

/// The identity a member asked for: a nick, and a login when they gave one.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Identity {
	pub nick: String,
	pub sasl: Option<super::registration::SaslPlain>,
}

/// Read one submitted identity form back: what makes a nick or a password
/// valid on IRC is IRC's, checked whatever a client believed about the form
/// it drew. A login on a cleartext bridge is refused before any dial.
pub fn read_identity(answers: &crate::bridge::Answers, tls: bool) -> Result<Identity, Invalid> {
	let field = |id: &str| -> String {
		answers
			.get(id)
			.and_then(|text| text.as_str().map(String::from))
			.unwrap_or_default()
	};
	let nick = field(NICK_FIELD);
	let account = field(ACCOUNT_FIELD);
	let password = field(PASSWORD_FIELD);
	super::registration::validate_nick(&nick)?;
	if account.is_empty() && password.is_empty() {
		return Ok(Identity { nick, sasl: None });
	}
	if !tls {
		return Err(Invalid::CleartextLogin);
	}
	let sasl = super::registration::SaslPlain { account, password };
	super::registration::validate_sasl_plain(&sasl)?;
	Ok(Identity { nick, sasl: Some(sasl) })
}

/// Why a submitted identity form is refused. `Display` is the exact line
/// the reader sees.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Invalid {
	/// The nick or login was refused by IRC registration.
	Registration(RegistrationInvalid),
	/// A login was submitted on a bridge without TLS.
	CleartextLogin,
}

impl core::fmt::Display for Invalid {
	fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
		match self {
			Self::Registration(source) => write!(f, "{source}"),
			Self::CleartextLogin => {
				f.write_str("this bridge runs without TLS; a registered account needs an encrypted path")
			}
		}
	}
}

impl core::error::Error for Invalid {}

impl From<Invalid> for String {
	fn from(invalid: Invalid) -> Self {
		invalid.to_string()
	}
}

impl From<RegistrationInvalid> for Invalid {
	fn from(source: RegistrationInvalid) -> Self {
		Self::Registration(source)
	}
}

/// Every seat word a snapshot or form carries, kept together so a bound on
/// one is a bound on all.
pub fn phases() -> Vec<Phase> {
	alloc::vec![Phase::Rooms, Phase::Connecting, Phase::Linked, Phase::Failed]
}

#[cfg(test)]
mod tests {
	use super::*;
	use crate::bridge::Answers;

	#[test]
	fn every_invalid_variant_displays_its_operator_line() {
		assert_eq!(
			Invalid::CleartextLogin.to_string(),
			"this bridge runs without TLS; a registered account needs an encrypted path"
		);
		assert_eq!(
			Invalid::Registration(RegistrationInvalid::SaslAborted).to_string(),
			"IRC server aborted SASL authentication"
		);
	}

	fn view(phase: Phase) -> View {
		View {
			network: "libera".into(),
			phase,
			nick: "alice".into(),
		}
	}

	#[test]
	fn the_words_and_forms_follow_the_phase() {
		assert_eq!(words(&view(Phase::Rooms)), ("ROOMS", "Rooms only".into()));
		assert_eq!(words(&view(Phase::Linked)).1, "Rooms + libera as alice");
		let sealed = identity_form(&view(Phase::Linked), false, None, "irc.example:6697", true).unwrap();
		assert_eq!(sealed.fields.as_slice().len(), 2);
		assert_eq!(sealed.actions().len(), 2);
		assert!(sealed.actions()[0].confirm.is_some());
		assert_eq!(
			sealed.actions()[1].id.as_str(),
			LINK_ACTION,
			"the committing action is last"
		);
		assert!(
			sealed
				.encode()
				.unwrap()
				.contains("The connection reaches irc.example:6697.")
		);
		let clear = identity_form(&view(Phase::Rooms), false, None, "", false).unwrap();
		assert_eq!(clear.fields.as_slice().len(), 1);
		assert_eq!(clear.actions().len(), 1);
		assert!(clear.encode().unwrap().contains("not offered here"));
		let connecting = identity_form(&view(Phase::Connecting), true, None, "", true).unwrap();
		assert!(connecting.actions()[0].confirm.is_none());
		let login = identity_form(&view(Phase::Linked), false, Some("acct"), "", true).unwrap();
		let Field::Toggle(login) = &login.fields.as_slice()[1] else {
			panic!("the login is a toggle");
		};
		assert!(login.on, "a logged-in member's form opened as if they were not");
	}

	#[test]
	fn a_submitted_identity_is_validated_on_ircs_terms() {
		let anonymous = Answers::decode(r#"{"nick":"alice"}"#).unwrap();
		assert_eq!(
			read_identity(&anonymous, false).unwrap(),
			Identity {
				nick: "alice".into(),
				sasl: None
			}
		);
		let login = Answers::decode(r#"{"nick":"alice","account":"acct","password":"pw"}"#).unwrap();
		assert!(
			read_identity(&login, false)
				.unwrap_err()
				.to_string()
				.contains("encrypted")
		);
		assert!(read_identity(&login, true).unwrap().sasl.is_some());
		let bad = Answers::decode(r#"{"nick":"1bad"}"#).unwrap();
		assert!(read_identity(&bad, true).is_err());
	}
}
