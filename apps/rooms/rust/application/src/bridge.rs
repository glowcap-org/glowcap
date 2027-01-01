//! Bridge declarations decide which answers may be remembered. Platform
//! adapters carry forms and submissions without owning that policy.
use crate::text::DocumentText;

mod answers;
mod form;
pub mod gateway;
mod submission;
pub use answers::{Answers, Id};
pub use form::{Action, Confirm, Field, Form, Leaf, LeafRef, SecretField, TextField, TextOptions, ToggleField, Tone};
pub use submission::Submission;

pub const ASK: &str = "bridgeForm";
pub const SUBMIT: &str = "submitBridgeForm";
pub const MAX_JSON: usize = 16 * 1024;
/// A form is a bridge's description of an interface, so every part of it is
/// untrusted text with a bound. The bounds are what a real form needs and a
/// little over. A bridge that needs more is asking for a different interface.
pub const MAX_FIELDS: usize = 8;
pub const MAX_ACTIONS: usize = 3;
/// What a bridge may name as the reach of a form's answers: a room or a network
/// name.
pub const MAX_FORM_SCOPE: usize = 64;
pub const MAX_FORM_TITLE: usize = 60;
pub const MAX_FORM_SAID: usize = 240;
/// A label sits on a control, so it is short. It has room for a verb and a
/// service name, because a label cut short would drop the name of the service a
/// person is about to leave.
pub const MAX_FORM_LABEL: usize = 60;
pub const MAX_FORM_HINT: usize = 120;
/// Far above a nickname, because a value may be a token or a passphrase for
/// somebody else's service.
pub const MAX_FORM_VALUE: usize = 512;

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Error {
	Form,
	Json,
	Size,
	Answers,
	Action,
	Required(DocumentText),
}
impl core::fmt::Display for Error {
	fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
		f.write_str(match self {
			Self::Form => "the room answered an invalid bridge form",
			Self::Json => "the bridge form or answers are not valid JSON",
			Self::Size => "bridge form JSON is too long",
			Self::Answers => "bridge form answers are not valid",
			Self::Action => "the bridge form has no such action",
			Self::Required(label) => return write!(f, "{} is required.", label.utf8_lossy()),
		})
	}
}
impl core::error::Error for Error {}

pub fn read_form(reply: &impl crate::room::ArgumentView) -> Result<Option<Form>, Error> {
	if reply.is_null() || reply.text() == Some("") {
		return Ok(None);
	}
	Form::decode(reply.text().ok_or(Error::Form)?).map(Some)
}

fn check_size(raw: &str) -> Result<(), Error> {
	if raw.encode_utf16().take(MAX_JSON + 1).count() > MAX_JSON {
		Err(Error::Size)
	} else {
		Ok(())
	}
}
