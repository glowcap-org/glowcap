//! One line capability's protocol behavior. Possession authorizes a mutation.
//! The caller's nickname is not an authorization input. File resources move
//! between owners, and a refused command leaves both owned and staged files
//! untouched. The host adapter supplies only the calling session's staged files.
use super::{
	ArgumentView,
	message::{ChangeKind, LineId},
};
use alloc::{string::String, vec::Vec};
use core::{fmt, mem};

/// The longest line a room takes. A longer one is refused, never delivered in
/// part as if it were whole.
pub const MAX_LINE_BYTES: usize = 8192;
/// How many files one message may carry, which is also how many uploads one
/// connection may stage into its next message. The host's pending budget covers
/// uploads that are still arriving.
pub const MAX_MESSAGE_FILES: usize = 8;

/// A committed mutation, borrowing its text and surviving file resources.
/// The adapter retires removed resources, broadcasts this change, and updates
/// retained history. Encoding must borrow the files, never clone file bytes.
/// No change is produced for a repeated withdrawal. Effects are synchronous
/// handoffs here. Pending I/O and delivery failure belong to the session owner.
#[must_use = "a committed line change needs notification, file retirement, and history effects"]
#[derive(Debug)]
pub struct LineChange<'line, 'call, F> {
	pub id: LineId,
	pub from: &'line str,
	pub text: &'call str,
	pub kind: ChangeKind,
	/// Only a refile carries file records. An edit preserves the current files
	/// without re-exporting their capabilities.
	pub files: &'line [F],
	pub retired: Vec<F>,
}

/// Fully validated resulting state, borrowed only during effect admission.
/// Unlike the wire delta, an edit includes its preserved attachment selection.
pub struct Proposal<'a, F> {
	pub id: LineId,
	pub from: &'a str,
	pub text: &'a str,
	pub kind: ChangeKind,
	files: [Option<&'a F>; MAX_MESSAGE_FILES],
}
impl<F> Proposal<'_, F> {
	pub fn files(&self) -> impl Iterator<Item = &F> + Clone {
		self.files.iter().filter_map(|file| *file)
	}
}
#[derive(Debug)]
pub enum DispatchError<E> {
	Line(LineError),
	Admission(E),
}
impl<E> From<LineError> for DispatchError<E> {
	fn from(error: LineError) -> Self {
		Self::Line(error)
	}
}

/// The actor behind a line reference. A displayed LineId cannot look this up
/// through this API or recreate it after retirement. The CapTP adapter owns the
/// actor's lifetime and keeps it alive while any remote capability retains it.
#[derive(Debug)]
pub struct Line<F> {
	id: LineId,
	from: String,
	files: Vec<F>,
	/// Whether the line carries links, which stay until it is withdrawn.
	linked: bool,
	standing: Standing,
}

/// What a line has said so far. The room, a received direct line, and the
/// sender's own record of a direct line all keep it, so each announces a
/// line's first words as said.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Standing {
	/// Posted with links alone: no text and no files, so nothing is said yet.
	Unsaid,
	#[default]
	Said,
	Withdrawn,
}

impl Standing {
	/// The standing of a line just posted with `files` files.
	pub fn posted(posted: Posted, files: usize) -> Self {
		match posted {
			Posted::Linked { with_words: false } if files == 0 => Self::Unsaid,
			_ => Self::Said,
		}
	}
	/// The change word for a change of kind `kind` that sets `text`. The first
	/// words of an unsaid line are announced as said.
	pub fn announced(self, kind: ChangeKind, text: &str) -> ChangeKind {
		if self == Self::Unsaid && kind == ChangeKind::Edited && !text.is_empty() {
			ChangeKind::Said
		} else {
			kind
		}
	}
	/// The standing once a change of kind `kind` committed with `text` and
	/// `files` files left on the line.
	pub fn after(self, kind: ChangeKind, text: &str, files: usize) -> Self {
		match (self, kind) {
			(_, ChangeKind::Withdrawn) => Self::Withdrawn,
			(Self::Unsaid, _) if files > 0 || !text.is_empty() => Self::Said,
			_ => self,
		}
	}
	/// Whether this is the standing every line has unless it was posted wordless.
	pub fn is_said(&self) -> bool {
		*self == Self::Said
	}
}

/// How a line was posted: with nothing to link, or carrying links, with or
/// without words of its own.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Posted {
	Plain,
	Linked { with_words: bool },
}

impl Posted {
	/// The posting of a line that carries `linked` links and `text`.
	pub fn of(linked: bool, text: &str) -> Self {
		if linked {
			Self::Linked {
				with_words: !text.is_empty(),
			}
		} else {
			Self::Plain
		}
	}
}

impl<F> Line<F> {
	/// Files already admitted by the posting owner. On excess count, return all
	/// resources to that owner without constructing an actor or dropping a file.
	pub fn new(id: LineId, from: String, files: Vec<F>) -> Result<Self, Vec<F>> {
		if files.len() > MAX_MESSAGE_FILES {
			return Err(files);
		}
		Ok(Self {
			id,
			from,
			files,
			linked: false,
			standing: Standing::Said,
		})
	}
	/// How the line was posted. A line is its text, its files, and its links,
	/// so refiling one that carries links to no caption and no files leaves a
	/// line, and withdrawing it takes the verb that says so. A line posted with
	/// links alone has said nothing until it is given words or files, and the
	/// room announces those first words as said.
	#[must_use]
	pub fn posted(mut self, posted: Posted) -> Self {
		self.linked = matches!(posted, Posted::Linked { .. });
		self.standing = Standing::posted(posted, self.files.len());
		self
	}

	pub fn files(&self) -> &[F] {
		&self.files
	}
	pub fn id(&self) -> LineId {
		self.id
	}

	pub fn is_withdrawn(&self) -> bool {
		self.standing == Standing::Withdrawn
	}

	/// Dispatch an existing Rooms line verb. Incoming arguments stay borrowed
	/// and in the binding's custody, including when nested capabilities refuse
	/// the whole call. The staged batch must be the calling session's, even when
	/// the line capability was handed to that session by someone else.
	pub fn dispatch<'line, 'call, A: ArgumentView>(
		&'line mut self,
		verb: &str,
		args: &'call [A],
		staged: &mut Vec<F>,
	) -> Result<Option<LineChange<'line, 'call, F>>, LineError> {
		match self.dispatch_with(verb, args, staged, |_| Ok::<_, core::convert::Infallible>(())) {
			Ok(change) => Ok(change.map(|((), change)| change)),
			Err(DispatchError::Line(error)) => Err(error),
			Err(DispatchError::Admission(never)) => match never {},
		}
	}

	/// Validate first, then reserve effects, then commit. Refusal invokes no
	/// mutation and leaves staged custody intact. Admission runs at most once.
	pub fn dispatch_with<'line, 'call, A: ArgumentView, R, E>(
		&'line mut self,
		verb: &str,
		args: &'call [A],
		staged: &mut Vec<F>,
		admit: impl FnOnce(Proposal<'_, F>) -> Result<R, E>,
	) -> Result<Option<(R, LineChange<'line, 'call, F>)>, DispatchError<E>> {
		if args.iter().any(ArgumentView::contains_capability) {
			return Err(LineError::UnexpectedCapability.into());
		}
		match verb {
			crate::protocol_data::EDIT => {
				self.require_live()?;
				let text = match args {
					[value] => value.text().ok_or(LineError::EditArguments)?,
					_ => return Err(LineError::EditArguments.into()),
				};
				check_text(text, LineError::TextTooLong)?;
				let kind = self.standing.announced(ChangeKind::Edited, text);
				let reservation = self.propose(text, kind, self.files.iter(), admit)?;
				self.standing = self.standing.after(kind, text, self.files.len());
				Ok(Some((reservation, self.change(text, kind, Vec::new()))))
			}
			crate::protocol_data::REFILE => {
				self.require_live()?;
				let caption = args
					.first()
					.and_then(ArgumentView::text)
					.ok_or(LineError::CaptionRequired)?;
				check_text(caption, LineError::CaptionTooLong)?;
				// Fixed scratch bounds peer-controlled work and carries no resource
				// ownership. Validate every selection before draining either owner.
				let mut keep = [0_usize; MAX_MESSAGE_FILES];
				let mut count = 0;
				let mut seen = [false; MAX_MESSAGE_FILES];
				for arg in &args[1..] {
					let raw = arg.integer().ok_or(LineError::FileIndexType)?;
					let index = usize::try_from(raw)
						.ok()
						.filter(|&at| at < self.files.len())
						.ok_or(LineError::FileIndexOutOfRange(raw))?;
					if seen[index] {
						return Err(LineError::DuplicateFile(index).into());
					}
					seen[index] = true;
					keep[count] = index;
					count += 1;
				}
				if staged.len() > MAX_MESSAGE_FILES - count {
					return Err(LineError::TooManyFiles.into());
				}
				let kind = if count == 0 && staged.is_empty() && caption.is_empty() && !self.linked {
					ChangeKind::Withdrawn
				} else {
					ChangeKind::Refiled
				};
				let reservation = self.propose(
					caption,
					kind,
					keep[..count]
						.iter()
						.map(|&index| &self.files[index])
						.chain(staged.iter()),
					admit,
				)?;
				let mut replacement = Vec::with_capacity(count + staged.len());
				let mut retired = Vec::with_capacity(self.files.len() - count);
				let mut slots: [Option<F>; MAX_MESSAGE_FILES] = core::array::from_fn(|_| None);
				for (slot, file) in slots.iter_mut().zip(self.files.drain(..)) {
					*slot = Some(file);
				}
				#[expect(
					clippy::expect_used,
					reason = "the refile check above admitted `keep` as distinct indexes below the file count"
				)]
				for &index in &keep[..count] {
					replacement.push(slots[index].take().expect("validated distinct file index"));
				}
				retired.extend(slots.into_iter().flatten());
				replacement.append(staged);
				self.files = replacement;
				self.standing = self.standing.after(kind, caption, self.files.len());
				Ok(Some((reservation, self.change(caption, kind, retired))))
			}
			crate::protocol_data::WITHDRAW => {
				if !args.is_empty() {
					return Err(LineError::WithdrawArguments.into());
				}
				if self.standing == Standing::Withdrawn {
					return Ok(None);
				}
				let reservation = self.propose("", ChangeKind::Withdrawn, core::iter::empty(), admit)?;
				self.standing = Standing::Withdrawn;
				let retired = mem::take(&mut self.files);
				Ok(Some((reservation, self.change("", ChangeKind::Withdrawn, retired))))
			}
			_ => Err(LineError::UnknownMethod(verb.into()).into()),
		}
	}

	fn propose<'a, R, E>(
		&'a self,
		text: &'a str,
		kind: ChangeKind,
		files: impl Iterator<Item = &'a F>,
		admit: impl FnOnce(Proposal<'_, F>) -> Result<R, E>,
	) -> Result<R, DispatchError<E>> {
		let mut selection = [None; MAX_MESSAGE_FILES];
		for (slot, file) in selection.iter_mut().zip(files) {
			*slot = Some(file);
		}
		admit(Proposal {
			id: self.id,
			from: &self.from,
			text,
			kind,
			files: selection,
		})
		.map_err(DispatchError::Admission)
	}

	fn require_live(&self) -> Result<(), LineError> {
		if self.standing == Standing::Withdrawn {
			Err(LineError::Withdrawn)
		} else {
			Ok(())
		}
	}

	fn change<'line, 'call>(
		&'line self,
		text: &'call str,
		kind: ChangeKind,
		retired: Vec<F>,
	) -> LineChange<'line, 'call, F> {
		LineChange {
			id: self.id,
			from: &self.from,
			text,
			kind,
			retired,
			files: if kind == ChangeKind::Refiled { &self.files } else { &[] },
		}
	}
}

fn check_text(text: &str, refusal: LineError) -> Result<(), LineError> {
	if text.len() > MAX_LINE_BYTES {
		Err(refusal)
	} else {
		Ok(())
	}
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum LineError {
	UnexpectedCapability,
	Withdrawn,
	EditArguments,
	WithdrawArguments,
	CaptionRequired,
	TextTooLong,
	CaptionTooLong,
	FileIndexType,
	FileIndexOutOfRange(i128),
	DuplicateFile(usize),
	TooManyFiles,
	UnknownMethod(String),
}

impl fmt::Display for LineError {
	fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
		f.write_str(match self {
			Self::UnexpectedCapability => "a line does not take capability arguments",
			Self::Withdrawn => "that line was withdrawn",
			Self::EditArguments => "edit needs one text value",
			Self::WithdrawArguments => "withdraw takes no arguments",
			Self::CaptionRequired => "refile needs a caption",
			Self::TextTooLong => return write!(f, "a line may be at most {MAX_LINE_BYTES} bytes"),
			Self::CaptionTooLong => return write!(f, "a caption may be at most {MAX_LINE_BYTES} bytes"),
			Self::FileIndexType => "refile keeps files by index",
			Self::FileIndexOutOfRange(index) => return write!(f, "no file at index {index} on this line"),
			Self::DuplicateFile(index) => return write!(f, "file {index} is kept twice"),
			Self::TooManyFiles => return write!(f, "a message may carry at most {MAX_MESSAGE_FILES} files"),
			Self::UnknownMethod(verb) => return write!(f, "a line has no method {verb}"),
		})
	}
}

impl core::error::Error for LineError {}

#[cfg(test)]
mod tests {
	use super::*;
	use crate::room::test_value::Value;

	fn unsaid() -> Line<u8> {
		Line::new(LineId::new(1).unwrap(), "ada".into(), Vec::new())
			.unwrap()
			.posted(Posted::of(true, ""))
	}
	fn kind(line: &mut Line<u8>, verb: &str, args: &[Value]) -> ChangeKind {
		line.dispatch(verb, args, &mut Vec::new()).unwrap().unwrap().kind
	}

	#[test]
	fn the_first_words_of_a_wordless_linked_line_are_said_and_later_ones_are_edits() {
		let mut line = unsaid();
		assert_eq!(
			kind(&mut line, "edit", &[Value::Text(String::new())]),
			ChangeKind::Edited
		);
		assert_eq!(
			kind(&mut line, "edit", &[Value::Text("first".into())]),
			ChangeKind::Said
		);
		assert_eq!(
			kind(&mut line, "edit", &[Value::Text("second".into())]),
			ChangeKind::Edited
		);
	}

	#[test]
	fn a_refused_edit_leaves_a_wordless_line_unsaid() {
		let mut line = unsaid();
		let long = Value::Text("x".repeat(MAX_LINE_BYTES + 1));
		assert!(line.dispatch("edit", &[long], &mut Vec::new()).is_err());
		let no = [Value::Text("no".into())];
		let admitted = line.dispatch_with("edit", &no, &mut Vec::new(), |_| Err::<(), _>("full"));
		assert!(matches!(admitted, Err(DispatchError::Admission("full"))));
		assert_eq!(kind(&mut line, "edit", &[Value::Text("yes".into())]), ChangeKind::Said);
	}

	#[test]
	fn a_caption_gives_a_wordless_line_its_words_and_stays_a_refile() {
		let mut line = unsaid();
		assert_eq!(
			kind(&mut line, "refile", &[Value::Text("caption".into())]),
			ChangeKind::Refiled
		);
		assert_eq!(
			kind(&mut line, "edit", &[Value::Text("again".into())]),
			ChangeKind::Edited
		);
	}

	#[test]
	fn a_line_posted_with_words_or_without_links_never_announces_said_again() {
		for posted in [Posted::of(true, "words"), Posted::Plain] {
			let mut line = Line::new(LineId::new(1).unwrap(), "ada".into(), Vec::<u8>::new())
				.unwrap()
				.posted(posted);
			assert_eq!(kind(&mut line, "edit", &[Value::Text("x".into())]), ChangeKind::Edited);
		}
	}
}
