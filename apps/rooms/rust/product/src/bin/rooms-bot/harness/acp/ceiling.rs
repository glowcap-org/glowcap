//! The operator's ceiling over what an agent may do without asking. It answers
//! an adapter's permission request first, and leaves open only a request that
//! a person may still decide.
//!
//! A `full` bot allows whatever the adapter asks. A `safe` bot allows reading,
//! searching, and thinking inside the conversation's working directory, and
//! leaves everything else open. An open request offers only the choices that
//! decide this one request, so an approval can never grant more than it shows.
use crate::bot::harness::{Permission, lines};
use serde_json::{Value, json};
use std::{
	collections::HashSet,
	path::{Path, PathBuf},
};

/// What the ceiling says about one permission request.
#[derive(Debug, PartialEq, Eq)]
pub(super) enum Verdict {
	/// The outcome to answer with at once.
	Decided(Value),
	/// A request a person may decide, as the tool's title and the choices it
	/// offers by name and option id, with the outcome that declines it.
	Open {
		prompt: String,
		choices: Vec<(String, String)>,
		decline: Value,
	},
}

pub(super) struct Ceiling {
	permission: Permission,
	workdir: PathBuf,
}

/// The tool kinds a `safe` bot allows inside its working directory. Thinking
/// touches no file, so it needs no location.
const INSIDE: [&str; 2] = ["read", "search"];
const THINK: &str = "think";

impl Ceiling {
	pub(super) fn new(permission: Permission, workdir: &str) -> Self {
		Self {
			permission,
			workdir: PathBuf::from(workdir),
		}
	}

	/// The verdict on a `session/request_permission` with `params`. Any
	/// choice the ceiling would make picks the adapter's option of that kind,
	/// so the bot never answers with an option the adapter did not offer.
	pub(super) fn verdict(&self, params: &Value) -> Verdict {
		let options: Vec<(&str, &str, &str)> = params
			.get("options")
			.and_then(Value::as_array)
			.into_iter()
			.flatten()
			.filter_map(|option| {
				Some((
					lines::str_at(option, "/optionId")?,
					lines::str_at(option, "/name")?,
					lines::str_at(option, "/kind")?,
				))
			})
			.collect();
		let mut ids = HashSet::new();
		if options.iter().any(|option| !ids.insert(option.0)) {
			return Verdict::Decided(cancelled());
		}
		let first = |kind: &str| {
			options
				.iter()
				.find(|option| option.2 == kind)
				.map(|option| selected(option.0))
		};
		let decline = first("reject_once")
			.or_else(|| first("reject_always"))
			.unwrap_or_else(cancelled);
		let allow = match self.permission {
			Permission::Full => first("allow_once").or_else(|| first("allow_always")),
			Permission::Safe if self.inside(params) => first("allow_once"),
			Permission::Safe => None,
		};
		if let Some(allow) = allow {
			return Verdict::Decided(allow);
		}
		// Remembering an allowance would let later requests past the ceiling
		// without asking, so a safe approval offers to allow this one only.
		let choices: Vec<(String, String)> = options
			.iter()
			.filter(|option| matches!(option.2, "allow_once" | "reject_once" | "reject_always"))
			.map(|option| (option.1.to_owned(), option.0.to_owned()))
			.collect();
		let allows = options.iter().any(|option| option.2 == "allow_once");
		if self.permission == Permission::Full || !allows {
			return Verdict::Decided(decline);
		}
		let Some(title) = lines::str_at(params, "/title").filter(|title| !title.trim().is_empty()) else {
			return Verdict::Decided(decline);
		};
		let prompt = match lines::str_at(params, "/description").filter(|text| !text.is_empty()) {
			Some(description) => format!("{title}\n\n{description}"),
			None => title.to_owned(),
		};
		Verdict::Open {
			prompt,
			choices,
			decline,
		}
	}

	/// Whether the request's tool only reads, searches, or thinks, and every
	/// place it names resolves inside the working directory. A place that
	/// does not exist, or a link that leads out, is outside.
	fn inside(&self, params: &Value) -> bool {
		let Some(tool) = tool_subject(params) else {
			return false;
		};
		match lines::str_at(tool, "/kind") {
			Some(THINK) => true,
			Some(kind) if INSIDE.contains(&kind) => {
				let Ok(workdir) = self.workdir.canonicalize() else {
					return false;
				};
				let mut places = tool
					.get("locations")
					.and_then(Value::as_array)
					.into_iter()
					.flatten()
					.peekable();
				places.peek().is_some()
					&& places.all(|place| {
						lines::str_at(place, "/path").is_some_and(|path| within(&workdir, Path::new(path)))
					})
			}
			_ => false,
		}
	}
}

/// The v2 permission subject carries a tool-call update only for this variant.
pub(super) fn tool_subject(params: &Value) -> Option<&Value> {
	match lines::str_at(params, "/subject/type") {
		Some("tool_call") => params.pointer("/subject/toolCall"),
		_ => None,
	}
}

fn within(workdir: &Path, path: &Path) -> bool {
	path.is_absolute() && path.canonicalize().is_ok_and(|path| path.starts_with(workdir))
}

fn selected(option: &str) -> Value {
	json!({"outcome": "selected", "optionId": option})
}

fn cancelled() -> Value {
	json!({"outcome": "cancelled"})
}

#[cfg(test)]
mod tests;
