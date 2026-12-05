//! The reader for a terminal's bytes.
//!
//! It turns bytes into characters to print, controls, and the sequences this
//! emulator acts on. A sequence it does not know ends where its grammar says
//! it ends and produces nothing. A string a command addresses to the
//! terminal itself, such as a title or a clipboard write, is read to its end
//! and dropped whole. The reader keeps a fixed amount of state however long
//! a sequence runs.

use super::modes::Modes;
use serde::{Deserialize, Serialize};

/// The most numbers one sequence carries. A sequence with more keeps these
/// and drops the rest.
pub(super) const MAX_PARAMS: usize = 16;
/// The largest number a sequence carries. A longer run of digits stays here.
pub(super) const MAX_PARAM: u16 = 9999;

/// The character shown for bytes that are not one.
const DAMAGED: char = '\u{fffd}';

/// The numbers of one sequence, in order.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Params {
	values: [u16; MAX_PARAMS],
	len: u8,
	/// Bit `n` is set when number `n` followed a colon, which joins it to
	/// the number before it.
	joined: u16,
}
impl Params {
	pub(super) fn len(&self) -> usize {
		usize::from(self.len)
	}
	pub(super) fn at(&self, at: usize) -> Option<u16> {
		self.values.get(at).copied().filter(|_| at < self.len())
	}
	/// The number at `at`, or `default` when it is absent or zero.
	pub(super) fn or(&self, at: usize, default: u16) -> u16 {
		self.at(at).filter(|value| *value != 0).unwrap_or(default)
	}
	pub(super) fn joined(&self, at: usize) -> bool {
		at < self.len().min(MAX_PARAMS) && self.joined & (1 << at) != 0
	}
	fn push(&mut self, value: u16, joined: bool) {
		if self.len() < MAX_PARAMS {
			self.values[self.len()] = value;
			self.joined |= u16::from(joined) << self.len;
			self.len += 1;
		}
	}
}

/// One thing the bytes ask of the screen.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Action {
	Print(char),
	/// A control below the space character.
	Control(u8),
	/// An escape and its final byte, with nothing between.
	Escape(u8),
	/// A control sequence: its marker, which is zero when it has none, its
	/// numbers, and its final byte.
	Sequence {
		marker: u8,
		params: Params,
		end: u8,
	},
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
enum State {
	#[default]
	Ground,
	Escape,
	/// Inside an escape this emulator does not act on, up to its final byte.
	EscapeDropped,
	Sequence,
	/// Inside a string addressed to the terminal, up to its terminator.
	Text,
	TextEscape,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Parser {
	state: State,
	// A character in progress: the bytes still owed, the value so far, and
	// the least value this many bytes may encode.
	owed: u8,
	value: u32,
	least: u32,
	// A sequence in progress.
	params: Params,
	marker: u8,
	number: u16,
	next_joined: bool,
	started: bool,
	dropped: bool,
}

impl Parser {
	/// Advance the lexer, and the modes the bytes set, when the source drops
	/// old bytes.
	pub(super) fn discard(&mut self, bytes: &[u8], modes: &mut Modes) {
		for byte in bytes {
			self.advance(*byte, &mut |action| modes.act(&action));
		}
		*self = self.checkpoint();
	}

	fn checkpoint(&self) -> Self {
		match self.state {
			State::Ground if self.owed > 0 => Self {
				owed: self.owed,
				value: self.value,
				least: self.least,
				..Self::default()
			},
			State::Sequence if self.dropped => Self {
				state: State::Sequence,
				dropped: true,
				..Self::default()
			},
			State::Sequence => {
				let collecting = self.params.len() < MAX_PARAMS;
				Self {
					state: State::Sequence,
					params: self.params,
					marker: self.marker,
					number: if collecting { self.number } else { 0 },
					next_joined: collecting && self.next_joined,
					started: self.started,
					..Self::default()
				}
			}
			state => Self {
				state,
				..Self::default()
			},
		}
	}

	pub(super) fn ground(&self) -> bool {
		*self == Self::default()
	}

	pub(super) fn valid_prefix(&self) -> bool {
		if *self != self.checkpoint() {
			return false;
		}
		if self.state == State::Sequence {
			let len = self.params.len();
			return len <= MAX_PARAMS
				&& self.params.values[..len].iter().all(|value| *value <= MAX_PARAM)
				&& self.params.values[len..].iter().all(|value| *value == 0)
				&& self.params.joined & 1 == 0
				&& u32::from(self.params.joined) >> len == 0
				&& (self.marker == 0 || (b'<'..=b'?').contains(&self.marker))
				&& self.number <= MAX_PARAM
				&& (self.started || (len == 0 && self.number == 0 && !self.next_joined));
		}
		match (self.owed, self.least) {
			(0, 0) => true,
			(1, 0x80) => (2..=31).contains(&self.value),
			(2, 0x800) => self.value <= 15,
			(1, 0x800) => self.value <= 1023,
			(3, 0x1_0000) => self.value <= 4,
			(2, 0x1_0000) => self.value <= 319,
			(1, 0x1_0000) => self.value <= 20479,
			_ => false,
		}
	}

	pub(super) fn advance(&mut self, byte: u8, act: &mut impl FnMut(Action)) {
		if self.owed > 0 {
			if byte & 0xC0 == 0x80 {
				self.value = (self.value << 6) | u32::from(byte & 0x3F);
				self.owed -= 1;
				if self.owed == 0 {
					let ch = char::from_u32(self.value)
						.filter(|_| self.value >= self.least)
						.unwrap_or(DAMAGED);
					// The controls above the ASCII range act on nothing here.
					if !ch.is_control() {
						act(Action::Print(ch));
					}
				}
				return;
			}
			self.owed = 0;
			act(Action::Print(DAMAGED));
		}
		match self.state {
			State::Text => match byte {
				0x07 | 0x18 | 0x1A => self.state = State::Ground,
				0x1B => self.state = State::TextEscape,
				_ => {}
			},
			State::TextEscape => {
				if byte == b'\\' {
					self.state = State::Ground;
				} else {
					self.state = State::Escape;
					self.advance(byte, act);
				}
			}
			_ => match byte {
				0x18 | 0x1A => self.state = State::Ground,
				0x1B => self.state = State::Escape,
				0x00..=0x1F => act(Action::Control(byte)),
				0x7F => {}
				0x80..=0xFF => {
					self.state = State::Ground;
					self.lead(byte, act);
				}
				_ => self.inside(byte, act),
			},
		}
	}

	/// The first byte of a character past ASCII.
	fn lead(&mut self, byte: u8, act: &mut impl FnMut(Action)) {
		(self.owed, self.value, self.least) = match byte {
			0xC2..=0xDF => (1, u32::from(byte & 0x1F), 0x80),
			0xE0..=0xEF => (2, u32::from(byte & 0x0F), 0x800),
			0xF0..=0xF4 => (3, u32::from(byte & 0x07), 0x1_0000),
			_ => return act(Action::Print(DAMAGED)),
		};
	}

	/// A printable ASCII byte in whatever state the reader is in.
	fn inside(&mut self, byte: u8, act: &mut impl FnMut(Action)) {
		match self.state {
			State::Ground => act(Action::Print(char::from(byte))),
			State::Escape => match byte {
				b'[' => {
					*self = Self {
						state: State::Sequence,
						..Self::default()
					};
				}
				b']' | b'P' | b'X' | b'^' | b'_' => self.state = State::Text,
				0x20..=0x2F => self.state = State::EscapeDropped,
				_ => {
					self.state = State::Ground;
					act(Action::Escape(byte));
				}
			},
			State::EscapeDropped => {
				if byte >= 0x30 {
					self.state = State::Ground;
				}
			}
			State::Sequence => match byte {
				b'0'..=b'9' => {
					self.started = true;
					let digit = u16::from(byte - b'0');
					self.number = self.number.saturating_mul(10).saturating_add(digit).min(MAX_PARAM);
				}
				b':' | b';' => {
					self.started = true;
					self.params.push(self.number, self.next_joined);
					self.number = 0;
					self.next_joined = byte == b':';
				}
				b'<'..=b'?' => {
					if self.started || self.marker != 0 {
						self.dropped = true;
					}
					self.marker = byte;
				}
				0x20..=0x2F => self.dropped = true,
				_ => {
					if self.started {
						self.params.push(self.number, self.next_joined);
					}
					// A finished sequence leaves nothing behind, so two
					// readers that saw the same bytes are equal.
					let done = core::mem::take(self);
					if !done.dropped {
						act(Action::Sequence {
							marker: done.marker,
							params: done.params,
							end: byte,
						});
					}
				}
			},
			State::Text | State::TextEscape => {}
		}
	}
}
