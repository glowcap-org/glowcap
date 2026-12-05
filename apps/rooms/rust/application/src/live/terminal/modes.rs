//! The modes a command sets that outlive the bytes that set them. A screen
//! and a trim's checkpoint both read them here, so a screen drawn after a
//! trim starts where the trimmed bytes left it.
use super::{
	parse::{Action, Params},
	row::Style,
};
use serde::{Deserialize, Serialize};

/// One mode change an action asks for.
pub(super) enum Set<'a> {
	Wraps(bool),
	Cursor(bool),
	Alternate(bool),
	/// Keep the cursor (on) or go back to the one kept (off).
	Kept(bool),
	Style(&'a Params),
	Reset,
}

/// Each mode change `action` asks for, in order.
pub(super) fn each(action: &Action, mut set: impl FnMut(Set<'_>)) {
	match action {
		Action::Escape(b'c') => set(Set::Reset),
		Action::Sequence {
			marker: 0,
			params,
			end: b'm',
		} => set(Set::Style(params)),
		Action::Sequence {
			marker: b'?',
			params,
			end: end @ (b'h' | b'l'),
		} => {
			let on = *end == b'h';
			for at in 0..params.len() {
				match params.or(at, 0) {
					7 => set(Set::Wraps(on)),
					25 => set(Set::Cursor(on)),
					47 | 1047 | 1049 => set(Set::Alternate(on)),
					1048 => set(Set::Kept(on)),
					_ => {}
				}
			}
		}
		_ => {}
	}
}

/// What the trimmed bytes left set. A kept cursor is positional and is not
/// carried, so a screen starts from the style current at the trim.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Modes {
	pub(super) alternate: bool,
	pub(super) wraps: bool,
	pub(super) cursor: bool,
	pub(super) style: Style,
}
impl Default for Modes {
	fn default() -> Self {
		Self {
			alternate: false,
			wraps: true,
			cursor: true,
			style: Style::default(),
		}
	}
}
impl Modes {
	/// Whether nothing differs from a screen nothing was written to.
	pub(super) fn ground(&self) -> bool {
		*self == Self::default()
	}
	pub(super) fn valid(&self) -> bool {
		self.style.valid()
	}
	/// Follow one action as a screen would.
	pub(super) fn act(&mut self, action: &Action) {
		each(action, |change| match change {
			Set::Wraps(on) => self.wraps = on,
			Set::Cursor(on) => self.cursor = on,
			Set::Alternate(on) => self.alternate = on,
			Set::Style(params) => self.style.select(params),
			Set::Reset => *self = Self::default(),
			Set::Kept(_) => {}
		});
	}
}
