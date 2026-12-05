//! A screen's modes. A screen's state has three parts: the cells, the
//! positions (where the cursor is, whether its row is full, and where a kept
//! cursor sits), and the modes, which are everything else that decides what
//! later bytes do. A trim loses the cells and the positions and keeps every
//! mode. `Modes` is that third part whole: a screen holds it as its only copy,
//! and `Modes::set` is the one function that writes it, one change at a time
//! in the order the bytes give them. A screen calls it for each change before
//! it moves what that change moves, and a trim's checkpoint calls it through
//! `Modes::act`.
use super::{
	MAX_ROWS,
	parse::{Action, Params},
	row::Style,
};
use serde::{Deserialize, Deserializer, Serialize};

/// One mode change an action asks for.
#[derive(Clone, Copy)]
pub(super) enum Set<'a> {
	Wraps(bool),
	Cursor(bool),
	Alternate(bool),
	/// Keep the cursor (on) or go back to the one kept (off).
	Kept(bool),
	Style(&'a Params),
	Region(&'a Params),
	Reset,
}

/// Each mode change `action` asks for, in order. A screen follows the same
/// changes with the cells and positions they move.
pub(super) fn each(action: &Action, mut set: impl FnMut(Set<'_>)) {
	match action {
		Action::Escape(b'c') => set(Set::Reset),
		Action::Escape(b'7') => set(Set::Kept(true)),
		Action::Escape(b'8') => set(Set::Kept(false)),
		Action::Sequence { marker: 0, params, end } => match end {
			b'm' => set(Set::Style(params)),
			b'r' => set(Set::Region(params)),
			b's' => set(Set::Kept(true)),
			b'u' => set(Set::Kept(false)),
			_ => {}
		},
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

/// A scroll region as the command asked for it: its first and last rows,
/// counted from one, the last zero when it is the screen's last. A screen
/// resolves it against its own size, so it holds at any size the bytes are
/// drawn at. A region that is the whole screen at every size is none.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Region {
	top: u16,
	bottom: u16,
}
impl Region {
	fn asked(params: &Params) -> Option<Self> {
		// A last row past every size is the screen's last row.
		let bottom = params.or(1, 0);
		let region = Self {
			top: params.or(0, 1),
			bottom: if bottom < MAX_ROWS { bottom } else { 0 },
		};
		region.valid().then_some(region)
	}
	fn valid(self) -> bool {
		let below = if self.bottom == 0 {
			self.top > 1
		} else {
			self.top < self.bottom && self.bottom < MAX_ROWS
		};
		(1..MAX_ROWS).contains(&self.top) && below
	}
}

/// What decides how later bytes act on a screen.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Modes {
	/// Whether a character past the last column starts the next row.
	wraps: bool,
	/// Whether the command wants the cursor drawn.
	cursor: bool,
	/// The style the next character is written in.
	style: Style,
	/// The style a kept cursor writes in.
	kept: Style,
	/// The main screen's style, set aside while the alternate screen shows.
	main: Option<Style>,
	region: Option<Region>,
}
impl Default for Modes {
	fn default() -> Self {
		Self {
			wraps: true,
			cursor: true,
			style: Style::default(),
			kept: Style::default(),
			main: None,
			region: None,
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
			&& self.kept.valid()
			&& self.main.is_none_or(Style::valid)
			&& self.region.is_none_or(Region::valid)
	}
	pub(super) fn wraps(&self) -> bool {
		self.wraps
	}
	pub(super) fn cursor(&self) -> bool {
		self.cursor
	}
	pub(super) fn style(&self) -> Style {
		self.style
	}
	pub(super) fn alternate(&self) -> bool {
		self.main.is_some()
	}
	/// The first and last rows that scroll on a screen of `rows`, counted
	/// from zero.
	pub(super) fn region(&self, rows: u16) -> (u16, u16) {
		let whole = (0, rows - 1);
		let Some(Region { top, bottom }) = self.region else {
			return whole;
		};
		let last = if bottom == 0 { rows } else { bottom.min(rows) };
		if top < last { (top - 1, last - 1) } else { whole }
	}

	/// Follow every mode change of one action, in order.
	pub(super) fn act(&mut self, action: &Action) {
		each(action, |change| self.set(change));
	}
	/// Apply one mode change. Nothing else writes a mode.
	pub(super) fn set(&mut self, change: Set<'_>) {
		match change {
			Set::Wraps(on) => self.wraps = on,
			Set::Cursor(on) => self.cursor = on,
			Set::Alternate(true) => {
				if self.main.is_none() {
					self.main = Some(self.style);
					self.region = None;
				}
			}
			Set::Alternate(false) => {
				if let Some(main) = self.main.take() {
					self.style = main;
					self.region = None;
				}
			}
			Set::Kept(true) => self.kept = self.style,
			Set::Kept(false) => self.style = self.kept,
			Set::Style(params) => self.style.select(params),
			Set::Region(params) => self.region = Region::asked(params),
			Set::Reset => *self = Self::default(),
		}
	}
}

/// Read a state's modes. A state leaves out the modes of a fresh screen, so
/// one that carries them is refused.
pub(super) fn carried<'de, D: Deserializer<'de>>(from: D) -> Result<Modes, D::Error> {
	let modes = Modes::deserialize(from)?;
	if modes.ground() {
		return Err(serde::de::Error::custom(
			"a state leaves out the modes of a fresh screen",
		));
	}
	Ok(modes)
}
