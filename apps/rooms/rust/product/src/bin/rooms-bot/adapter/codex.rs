//! Codex, run through its published adapter. Codex's sandbox confines
//! writes but not reads, so only a full run is held, in the adapter's mode
//! with full access. A run that loads nothing installed gets its own
//! `CODEX_HOME` holding only a link to the operator's sign-in, which drops
//! the operator's configuration, instruction files, hooks, and MCP servers.
//! A run that loads what its operator installed uses the operator's own
//! home. Codex takes the bot's instructions after its own and runs no
//! scheduled check-in, because its adapter cannot replace them.
use super::{
	Options,
	published::{Launch, UPDATE_THE_ADAPTER},
};
use crate::bot::harness::{
	Extensions, Permission, Prepare,
	acp::{asked::form, status_kind},
	lines::str_at,
};
use serde_json::Value;
use std::path::PathBuf;

/// The program of the adapter, found on `PATH`.
pub const PROGRAM: &str = "codex-acp";

/// The mode that runs every command without asking and outside any sandbox.
const FULL_ACCESS: &str = "agent-full-access";

/// Why a safe run is refused.
const UNCONFINED: &str = "Codex cannot be held to its working directory, because its sandbox confines writes but \
	not reads. Use --permission full, in a container or as a separate user if the machine matters";

/// Why a scheduled check-in is refused.
pub const NO_CHECK_IN: &str =
	"Codex runs no scheduled check-in, because its adapter cannot replace Codex's own instructions";

/// Why a run that loads nothing installed cannot start.
const NO_SIGN_IN: &str = "the Codex sign-in cannot be found. Set HOME or CODEX_HOME";

/// What Codex says when its own service fails inside.
const HIGH_DEMAND: &str = "We’re currently experiencing high demand, which may cause temporary errors.";

/// The class a client reads of a turn the adapter failed with an internal
/// `error`, from its message, because Codex's adapter gives no `data`. The
/// first `status` a number follows names a model service's answer: 403 is a
/// policy refusal, and any 4xx past the classes every agent shares is an
/// invalid request. The adapter fails a 401 as a sign-in itself, so one that
/// arrives here has no class. Codex's sentence for its service's own failure
/// is an overload, and a stream that ended early is a lost connection.
pub fn failure_kind(error: &Value) -> Option<&'static str> {
	let message = error.get("message")?.as_str()?;
	if let Some(status) = status(message) {
		return match status {
			401 => None,
			403 => Some("policy"),
			status => status_kind(status).or_else(|| (400..500).contains(&status).then_some("invalid_request")),
		};
	}
	if message.contains(HIGH_DEMAND) {
		return Some("overloaded");
	}
	message
		.starts_with("stream disconnected before completion")
		.then_some("connection")
}

/// The number after the first `status` in `message` that one follows, past
/// an optional `:` and spaces.
fn status(message: &str) -> Option<u64> {
	message.split("status").skip(1).find_map(|rest| {
		let rest = rest.strip_prefix(':').unwrap_or(rest).trim_start_matches(' ');
		rest.split(|c: char| !c.is_ascii_digit()).next()?.parse().ok()
	})
}

/// The sentence the adapter gives as the `message` of every form of
/// questions.
const NEEDS_INPUT: &str = "Codex needs your input to continue.";

/// The option the adapter adds to a question whose written answer goes in
/// its note, by its value and its description.
const NONE_OF_THE_ABOVE: (&str, &str) = ("None of the above", "Provide a different answer in the note field.");

/// Make an `elicitation/create` request's `params` that carry Codex's
/// questions read as those questions:
///
/// - A note field, marked with the role `user_note` and the question it
///   belongs to, is named as that question's written answer when it is a
///   plain written field beside a choice.
/// - The option [`NONE_OF_THE_ABOVE`] the adapter adds to such a choice to
///   point to the note leaves the list and is named as the value the choice
///   takes when the answer is only written, which is the answer the adapter
///   reads as the note alone. A choice that lists an option of its own by
///   that name has none added, so nothing leaves it, and a written-only
///   answer to it holds only the note.
/// - A question loses its `description`, the short tag Codex's own screen
///   shows beside it, when it has a `title`, which holds the question.
/// - A `message` that is [`NEEDS_INPUT`] becomes empty, because it says
///   nothing the questions do not.
///
/// A form with no Codex marks on its fields is not Codex's question and
/// passes through unchanged.
pub fn questions(params: &mut Value) {
	let Some(properties) = params
		.pointer_mut("/requestedSchema/properties")
		.and_then(Value::as_object_mut)
	else {
		return;
	};
	if !properties.values().any(|property| marks(property).is_some()) {
		return;
	}
	let notes: Vec<(String, String)> = properties
		.iter()
		.filter_map(|(field, property)| {
			let marks = marks(property)?;
			let question = str_at(marks, "/questionId").filter(|_| str_at(marks, "/role") == Some("user_note"))?;
			Some((question.to_owned(), field.clone()))
		})
		.collect();
	for (question, note) in &notes {
		if !form::pair_written_answer(properties, question, note) {
			continue;
		}
		let options = properties
			.get_mut(question)
			.and_then(|property| property.get_mut("oneOf"))
			.and_then(Value::as_array_mut);
		let Some(options) = options else {
			continue;
		};
		let (value, description) = NONE_OF_THE_ABOVE;
		let listed = options.len();
		options.retain(|option| {
			str_at(option, "/const") != Some(value) || str_at(option, "/description") != Some(description)
		});
		if options.len() < listed
			&& let Some(property) = properties.get_mut(question)
		{
			form::name_written_only_choice(property, value);
		}
	}
	for property in properties.values_mut() {
		let question = marks(property).is_some_and(|marks| marks.get("role").is_none());
		if question
			&& str_at(property, "/title").is_some()
			&& let Some(property) = property.as_object_mut()
		{
			property.remove("description");
		}
	}
	if str_at(params, "/message") == Some(NEEDS_INPUT) {
		params["message"] = "".into();
	}
}

/// What Codex marks on a field of its form.
fn marks(property: &Value) -> Option<&Value> {
	property.pointer("/_meta/codex")
}

/// The operator's sign-in file, found the way Codex finds it: in
/// `CODEX_HOME`, else in `~/.codex`.
pub fn sign_in() -> Option<PathBuf> {
	let home = std::env::var_os("CODEX_HOME")
		.map(PathBuf::from)
		.or_else(|| std::env::var_os("HOME").map(|home| PathBuf::from(home).join(".codex")));
	home.map(|home| home.join("auth.json"))
}

/// Why Codex cannot hold a run with `permission` and `extensions`, and the
/// sign-in a run that loads nothing links when it can.
pub fn supports(permission: Permission, extensions: Extensions) -> Result<Option<PathBuf>, String> {
	if permission == Permission::Safe {
		return Err(UNCONFINED.into());
	}
	match extensions {
		Extensions::Installed => Ok(None),
		Extensions::None => sign_in()
			.filter(|auth| auth.exists())
			.map(Some)
			.ok_or_else(|| NO_SIGN_IN.into()),
	}
}

/// How Codex's adapter runs and opens a session with `options`, linking
/// the sign-in at `auth` into a run's own home, or why it cannot.
pub fn launch(options: &Options, auth: Option<PathBuf>) -> Result<Launch, String> {
	if options.permission == Permission::Safe {
		return Err(UNCONFINED.into());
	}
	let mut launch = Launch {
		program: PROGRAM.into(),
		env: vec![("INITIAL_AGENT_MODE".into(), FULL_ACCESS.into())],
		prepare: Vec::new(),
		mode: FULL_ACCESS,
		withheld: UPDATE_THE_ADAPTER,
		meta: None,
		servers: true,
		forms: Some(questions),
		failures: Some(failure_kind),
		confined: false,
	};
	if options.extensions == Extensions::None {
		let home = options
			.sessions
			.clone()
			.ok_or("a run that loads nothing names its --sessions")?;
		let auth = auth.ok_or(NO_SIGN_IN)?;
		launch.prepare = vec![
			Prepare::Dir(home.clone()),
			Prepare::Link {
				target: auth,
				at: home.join("auth.json"),
			},
		];
		launch.env.push(("CODEX_HOME".into(), home.into()));
	}
	Ok(launch)
}

#[cfg(test)]
mod tests {
	use super::*;

	fn options(permission: Permission, extensions: Extensions) -> Options {
		Options {
			permission,
			extensions,
			sessions: Some("/w/bot/harness/codex/c1".into()),
			..Options::default()
		}
	}

	#[test]
	fn a_run_that_loads_nothing_gets_a_home_holding_only_the_sign_in() {
		let auth = PathBuf::from("/home/op/.codex/auth.json");
		let launch = launch(&options(Permission::Full, Extensions::None), Some(auth.clone())).unwrap();
		assert_eq!(
			(launch.program.clone(), launch.mode, launch.servers),
			(PROGRAM.into(), FULL_ACCESS, true)
		);
		assert_eq!(
			launch.prepare,
			vec![
				Prepare::Dir("/w/bot/harness/codex/c1".into()),
				Prepare::Link {
					target: auth,
					at: "/w/bot/harness/codex/c1/auth.json".into(),
				},
			]
		);
		assert_eq!(
			launch.env,
			vec![
				("INITIAL_AGENT_MODE".into(), FULL_ACCESS.into()),
				("CODEX_HOME".into(), "/w/bot/harness/codex/c1".into()),
			]
		);
		let lost = super::launch(&options(Permission::Full, Extensions::None), None).unwrap_err();
		assert_eq!(lost, NO_SIGN_IN);
	}

	#[test]
	fn a_run_that_loads_what_its_operator_installed_keeps_the_operators_home() {
		let launch = launch(&options(Permission::Full, Extensions::Installed), None).unwrap();
		assert_eq!(launch.prepare, vec![]);
		assert_eq!(launch.env, vec![("INITIAL_AGENT_MODE".into(), FULL_ACCESS.into())]);
		assert_eq!(launch.meta, None);
	}

	/// Codex's adapter recorded failing a turn for a model service that
	/// answered 429, 503, 500, 400, 403, and 401, and for one it could not
	/// reach. Its sign-in failure carries the protocol's own code, which this
	/// class never reads.
	#[test]
	fn each_recorded_failure_reads_as_its_class() {
		let recorded = include_str!("../../../../tests/bot_harness/acp/codex-acp-2.15.0.failed-turns.jsonl");
		let classes: Vec<(i64, Option<&str>)> = recorded
			.lines()
			.map(|line| {
				let line: Value = serde_json::from_str(line).unwrap();
				let error = &line["params"]["update"]["error"];
				(error["code"].as_i64().unwrap(), failure_kind(error))
			})
			.collect();
		assert_eq!(
			classes,
			[
				(-32603, Some("rate_limited")),
				(-32603, Some("overloaded")),
				(-32603, Some("overloaded")),
				(-32603, None),
				(-32603, Some("policy")),
				(-32000, None),
				(-32603, Some("connection")),
			]
		);
	}

	/// The first `status` a number follows decides the class.
	#[test]
	fn a_status_in_the_message_names_the_class() {
		let read = |message: &str| failure_kind(&serde_json::json!({"code": -32603, "message": message}));
		let table = [
			("status: 429", Some("rate_limited")),
			("status 529", Some("overloaded")),
			("status 502", Some("provider_error")),
			("status 404", Some("invalid_request")),
			("status 401", None),
			("statuses 500, then status 429", Some("rate_limited")),
			("no status here", None),
		];
		for (message, class) in table {
			assert_eq!(read(message), class, "{message}");
		}
	}

	/// The request `codex-acp` 2.15.0 made for one question with two options.
	const ASK_QUESTION: &str = include_str!("../../../../tests/bot_harness/acp/codex-acp-2.15.0.ask-question.jsonl");

	/// The recorded question names its note as its written answer, names the
	/// option the adapter adds for the note as the value a written-only answer
	/// takes and takes it off the list, loses the tag beside the question and
	/// the adapter's sentence, and nothing else changes.
	#[test]
	fn a_recorded_question_names_its_note_and_asks_its_own_question() {
		let recorded = serde_json::from_str::<Value>(ASK_QUESTION).unwrap()["params"].take();
		assert_eq!(recorded["message"], NEEDS_INPUT);
		let mut params = recorded.clone();
		questions(&mut params);
		let mut expected = recorded;
		expected["message"] = "".into();
		let color = &mut expected["requestedSchema"]["properties"]["color"];
		assert_eq!(
			color.as_object_mut().unwrap().remove("description"),
			Some("Color".into())
		);
		assert_eq!(
			color["oneOf"].as_array_mut().unwrap().pop().unwrap()["const"],
			NONE_OF_THE_ABOVE.0
		);
		color["_meta"]["rooms.glowcap.dev:writtenAnswerField"] = "color_note".into();
		color["_meta"]["rooms.glowcap.dev:writtenOnlyChoice"] = NONE_OF_THE_ABOVE.0.into();
		assert_eq!(params, expected);
	}

	/// A form with no Codex marks on its fields is not Codex's question, and
	/// a note that names no choice beside it is no written answer.
	#[test]
	fn a_form_without_codex_marks_or_a_named_choice_keeps_its_fields() {
		let recorded = serde_json::from_str::<Value>(ASK_QUESTION).unwrap()["params"].take();
		let mut unmarked = recorded.clone();
		for field in ["color", "color_note"] {
			unmarked["requestedSchema"]["properties"][field]
				.as_object_mut()
				.unwrap()
				.remove("_meta");
		}
		let mut kept = unmarked.clone();
		questions(&mut kept);
		assert_eq!(kept, unmarked);

		let mut astray = recorded;
		astray["requestedSchema"]["properties"]["color_note"]["_meta"]["codex"]["questionId"] = "size".into();
		questions(&mut astray);
		let color = &astray["requestedSchema"]["properties"]["color"];
		assert_eq!(color["oneOf"].as_array().unwrap().len(), 3);
		assert_eq!(color["_meta"].get("rooms.glowcap.dev:writtenAnswerField"), None);
		assert_eq!(color["_meta"].get("rooms.glowcap.dev:writtenOnlyChoice"), None);
	}

	/// A question that already lists an option of its own by the adapter's
	/// name keeps it, and a written-only answer names no value for the choice.
	#[test]
	fn a_question_whose_own_option_has_the_adapters_name_keeps_it() {
		let mut params = serde_json::from_str::<Value>(ASK_QUESTION).unwrap()["params"].take();
		let color = &mut params["requestedSchema"]["properties"]["color"];
		color["oneOf"].as_array_mut().unwrap().pop();
		color["oneOf"][1]["const"] = NONE_OF_THE_ABOVE.0.into();
		let own = color["oneOf"].clone();
		questions(&mut params);
		let color = &params["requestedSchema"]["properties"]["color"];
		assert_eq!(color["oneOf"], own);
		assert_eq!(color["_meta"]["rooms.glowcap.dev:writtenAnswerField"], "color_note");
		assert_eq!(color["_meta"].get("rooms.glowcap.dev:writtenOnlyChoice"), None);
	}

	#[test]
	fn a_safe_run_is_refused() {
		for extensions in [Extensions::None, Extensions::Installed] {
			let refused = launch(&options(Permission::Safe, extensions), None).unwrap_err();
			assert_eq!(refused, UNCONFINED);
			assert_eq!(supports(Permission::Safe, extensions), Err(UNCONFINED.into()));
		}
	}
}
