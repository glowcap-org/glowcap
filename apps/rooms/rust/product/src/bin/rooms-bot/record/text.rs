//! The lines and paths a record shows. A title is a summary a reader scans, so
//! these cut and flatten where the body holds the exact text.
use rooms_application::{live::plain::MAX_TITLE_BYTES, text::is_control_or_direction};
use std::path::{Component, Path, PathBuf};

/// A title and whether more text could still change it.
#[derive(Debug, PartialEq, Eq)]
pub struct Title {
	pub text: String,
	/// Whether the title is final: the first line ended after it, or the title
	/// reached the longest one the kind takes.
	pub settled: bool,
}

/// The first line of `text` that holds anything but space, as one line of
/// plain text: each control or direction character becomes a space, the ends
/// are trimmed, and a line past the kind's bound is cut at a character
/// boundary. A title is a summary, and the body holds the exact text.
pub fn title(text: &str) -> Title {
	let mut lines = text.split('\n');
	let line = lines.find(|line| !line.trim().is_empty()).unwrap_or("");
	let ended = lines.next().is_some();
	let flat: String = line
		.chars()
		.map(|c| if is_control_or_direction(c) { ' ' } else { c })
		.collect();
	let mut title = flat.trim().to_owned();
	let whole = title.len();
	title.truncate(title.floor_char_boundary(MAX_TITLE_BYTES));
	Title {
		settled: ended || title.len() < whole,
		text: title,
	}
}

/// Where the turn works, so a path inside it is shown without the operator's
/// layout.
#[derive(Clone, Debug)]
pub struct Places {
	/// The turn's working directory, shown as the root of a relative path.
	pub workdir: PathBuf,
	/// The bot's home, shown as `~`.
	pub home: PathBuf,
	/// An inbox outside the working directory, shown as `inbox`.
	pub inbox: Option<PathBuf>,
}

impl Places {
	/// Show a path from its working directory, home, or inbox when it is
	/// inside one. A path that climbs out of a base with `..` is not inside it.
	pub fn shown(&self, path: &str) -> String {
		let at = Path::new(path);
		let within = |base: &Path| {
			let rest = at.strip_prefix(base).ok()?;
			let stays = !rest.components().any(|part| part == Component::ParentDir);
			stays.then(|| (base.components().count(), rest))
		};
		let rest = |rest: &Path| rest.to_str().filter(|rest| !rest.is_empty()).map(str::to_owned);
		if let Some((_, inside)) = self.inbox.as_deref().and_then(within) {
			return rest(inside).map_or_else(|| "inbox".to_owned(), |inside| format!("inbox/{inside}"));
		}
		match (within(&self.workdir), within(&self.home)) {
			(Some((work, inside)), home) if home.is_none_or(|(near, _)| work >= near) => {
				rest(inside).unwrap_or_else(|| ".".to_owned())
			}
			(_, Some((_, inside))) => rest(inside).map_or_else(|| "~".to_owned(), |inside| format!("~/{inside}")),
			_ => path.to_owned(),
		}
	}
}

/// The lines of a unified diff for one edit: what it removed and what it
/// added, each line after its mark. The lines hold no positions, because the
/// harness gives none.
pub fn patch(old: &str, new: &str) -> String {
	let mut patch = String::with_capacity(old.len() + new.len() + 8);
	marked(&mut patch, "-", old);
	marked(&mut patch, "+", new);
	patch
}

/// `note` as the comment lines a unified diff holds, which a reader draws
/// beside the changes and never applies.
pub fn note(text: &str) -> String {
	let mut note = String::with_capacity(text.len() + 8);
	marked(&mut note, "\\ ", text);
	note
}

/// What a task handed to a subagent is about, before its first line is taken
/// as a title: the summary when the harness gave one and the task otherwise,
/// after the subagent's name when it has one.
pub fn handed(name: Option<&str>, summary: Option<&str>, task: &str) -> String {
	let about = summary.unwrap_or(task);
	match name {
		Some(name) => format!("{name}: {}", about.trim_start()),
		None => about.to_owned(),
	}
}

/// A checklist's title: how far through it the agent is.
pub fn checked(done: usize, of: usize) -> String {
	format!("{done} of {of} done")
}

/// The notice for a checklist the harness could not write.
pub fn checklist_failed(result: &str) -> String {
	format!("The checklist could not be written: {result}")
}

/// The notice that stands where steps went unrecorded.
pub fn skipped(steps: u32) -> String {
	match steps {
		1 => "1 step is not shown here.".to_owned(),
		steps => format!("{steps} steps are not shown here."),
	}
}

/// The notice for an agent that answered with the no-reply mark.
pub fn declined() -> String {
	"The agent chose not to reply.".to_owned()
}

/// The notice for a run that failed and is tried again.
pub fn retrying(reason: &str) -> String {
	format!("Trying again after {reason}.")
}

fn marked(out: &mut String, mark: &str, text: &str) {
	for line in text.split_inclusive('\n') {
		out.push_str(mark);
		out.push_str(line);
		if !line.ends_with('\n') {
			out.push('\n');
		}
	}
}
