//! A view's selected root link and typed path through its children.
use super::super::{Depth, Held};
use crate::{
	room::links::{Invalid as LineLinkInvalid, LineLink},
	word::Word,
};
use alloc::{string::String, vec::Vec};

/// The most steps a view names beneath a link. Every object on the path is
/// a separate follow, held to the same session limits as a root.
pub const MAX_UNDER: usize = 4;

/// What a view asked for, at a depth: the object a link names, read as
/// `kind`, or one reached from it by the steps `under`. Two lines that name
/// one link as different kinds are two follows, and the host's answer
/// retires the one that is wrong.
#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub struct Wanted {
	kind: Word,
	link: String,
	depth: Depth,
	under: Vec<Opened>,
}
/// One step from an object to the one it opened under `number`, read as
/// `kind`. The object's host says whether the number names an object and
/// whether the share the session follows by shows it.
#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub struct Opened {
	pub number: Held,
	pub kind: Word,
}

impl Wanted {
	/// What a view wants, from the three words it says: a kind and a link
	/// held to what a line may carry, and a depth by its name.
	pub fn new(kind: &str, link: &str, depth: &str) -> Result<Self, Unwanted> {
		let linked = LineLink::new(kind, link).map_err(Unwanted::Link)?;
		Ok(Self {
			kind: linked.kind().clone(),
			link: linked.link().into(),
			depth: Depth::named(depth).ok_or(Unwanted::Depth)?,
			under: Vec::new(),
		})
	}
	/// The object this one opened under `number`, read as `kind`.
	pub fn under(mut self, number: Held, kind: &str) -> Result<Self, Unwanted> {
		if self.under.len() == MAX_UNDER {
			return Err(Unwanted::Under);
		}
		let kind = Word::new(kind).ok_or(Unwanted::Link(LineLinkInvalid::Kind))?;
		self.under.push(Opened { number, kind });
		Ok(self)
	}
	pub fn root_kind(&self) -> &Word {
		&self.kind
	}
	pub fn link(&self) -> &str {
		&self.link
	}
	pub fn depth(&self) -> Depth {
		self.depth
	}
	pub fn path(&self) -> &[Opened] {
		&self.under
	}

	/// The kind the wanted object is read as.
	pub fn reads_as(&self) -> &Word {
		self.under.last().map_or(&self.kind, |opened| &opened.kind)
	}
	/// The whole follow of the object this one is under, and the number it
	/// is opened under there. Only a whole copy holds every number its share
	/// shows, so a child at any depth is asked through that one.
	pub(super) fn parent(&self) -> Option<(Self, Held)> {
		let mut parent = self.clone();
		let opened = parent.under.pop()?;
		parent.depth = Depth::Whole;
		Some((parent, opened.number))
	}
}

/// Why a view's words name nothing a session could follow.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Unwanted {
	/// The kind or the link is not what a line may carry.
	Link(LineLinkInvalid),
	/// The depth is not one a session follows at.
	Depth,
	/// The steps beneath the link are more than `MAX_UNDER`.
	Under,
}
impl core::fmt::Display for Unwanted {
	fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
		match self {
			Self::Link(invalid) => invalid.fmt(f),
			Self::Depth => write!(
				f,
				"a view follows at the depth {} or {}",
				Depth::Brief.word(),
				Depth::Whole.word()
			),
			Self::Under => write!(f, "a view names at most {MAX_UNDER} steps beneath a link"),
		}
	}
}
impl core::error::Error for Unwanted {}
