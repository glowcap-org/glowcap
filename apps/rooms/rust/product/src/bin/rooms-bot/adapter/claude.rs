//! Claude Code, run through its published adapter. A run that loads nothing
//! installed asks Claude Code for its safe mode, which drops the operator's
//! hooks, MCP servers, plugins, and instruction files and keeps the sign-in,
//! and for settings from the operator's user settings alone, never from a
//! `.claude` directory the agent could write in its working directory. Safe
//! mode also drops a session's MCP servers, so only a run that loads what
//! its operator installed is given the Rooms server, and only a full one,
//! because Claude Code then reads whatever that home installs.
//!
//! A safe run holds each tool to the bot's directories with permission
//! rules, and a full run skips Claude Code's permission checks. A safe run
//! and a check-in also tell Claude Code it may never skip them, and run none
//! of its slash commands, which change its settings and its permission mode
//! without a tool. A check-in runs with no tools and no browser, reads only
//! the operator's user settings, and saves no session. The adapter takes these
//! through `_meta.claudeCode.options`, which it hands to Claude Code's SDK,
//! and the permission mode through the session's `mode` setting.
//!
//! The adapter asks Claude Code's questions as a form whose question `n` is
//! the choice field `question_<n>` with the written field
//! `question_<n>_custom` beside it, and [`questions`] hands the bot that
//! form as one that reads as the questions Claude Code asked. The adapter
//! ends a failed turn with an internal error whose `data.errorKind` names
//! Claude Code's class of the failure, which [`failure_kind`] reads.
//!
//! The adapter serves some commands itself, whatever Claude Code's own
//! settings say, and its `agent` setting selects an agent with tools of its
//! own, so a safe run and a check-in are confined and offer neither.
use super::{
	Options,
	published::{Launch, UPDATE_THE_ADAPTER},
};
use crate::bot::{
	harness::{Extensions, Permission, acp::asked::form},
	inbox::Reach,
};
use serde_json::{Value, json};
use std::{ffi::OsStr, path::Path};

/// The program of the adapter, found on `PATH`.
pub const PROGRAM: &str = "claude-agent-acp";

/// The tools a safe run offers. Each is limited by an allow rule below.
/// Asking the person is not among them: a run with no permission prompts
/// has nobody to answer the question tool, so Claude Code does not offer it.
const SAFE_TOOLS: [&str; 4] = ["Read", "Write", "Edit", "Bash"];
/// What a safe run may never write, even inside its working directory: the
/// project settings a later run would otherwise read.
const SAFE_DENIED: [&str; 2] = ["Write(./.claude/**)", "Edit(./.claude/**)"];

/// The mode that asks before each tool the rules do not allow, and the mode
/// that skips every check.
const ASKS: &str = "default";
const SKIPS: &str = "bypassPermissions";

/// What the operator can do when the adapter withholds the mode that skips
/// every check as the session opens. For the other mode it is
/// [`UPDATE_THE_ADAPTER`].
const SKIPS_WITHHELD: &str = "Claude Code skips permission checks only when its settings allow that mode, and \
	for root only with IS_SANDBOX set, so allow the mode or run the bot as another user";

/// Why a full run is refused where the adapter withholds the mode that
/// skips every check from root.
const ROOT_SKIPS: &str = "Claude Code skips permission checks only for a user other than root. Run the bot as \
	another user, or set IS_SANDBOX=1 where the bot already runs confined, as in a container";

/// Why a run that loads what its operator installed must be full.
const INSTALLED_IS_FULL: &str = "a run that loads what its operator installed reads that configuration, which a \
	safe run cannot hold. Use --extensions none or --permission full";

/// Characters a permission rule reads as more than a path: parentheses end
/// the rule, and the rest are pattern syntax that widens it, so a home at
/// `/bots/[ab]/home` would also match another bot's home.
const RULE_SYNTAX: [char; 11] = ['(', ')', '*', '?', '[', ']', '{', '}', '\\', '!', '#'];

/// A path a permission rule holds exactly: text with none of [`RULE_SYNTAX`].
fn rule_path(what: &str, path: &Path) -> Result<(), String> {
	match path.to_str() {
		Some(text) if !text.contains(RULE_SYNTAX) => Ok(()),
		_ => Err(format!(
			"the {what} {} cannot be written as a permission rule. Use a path without any of {}",
			path.display(),
			RULE_SYNTAX.iter().collect::<String>()
		)),
	}
}

/// The allow rules of a safe run. File tools take the path-scoped form,
/// because a bare `Write` rule is not confined to the working directory:
/// `./**` is the working directory, and `//<path>/**` the absolute home.
/// The shell may run only the bot's own actions, never another glowcap
/// command, because those can reach other sessions and other files.
fn safe_rules(glowcap: &str, home: &str, inbox: Option<&Reach>) -> Vec<String> {
	let mut rules = Vec::new();
	for tool in ["Read", "Write", "Edit"] {
		rules.push(format!("{tool}(./**)"));
	}
	for tool in ["Read", "Write", "Edit"] {
		rules.push(format!("{tool}(/{home}/**)"));
	}
	if let Some(inbox) = inbox {
		rules.push(format!("Read(/{}/**)", inbox.pattern().display()));
	}
	for verb in crate::bot::act::Verb::ALL.map(crate::bot::act::Verb::name) {
		rules.push(format!("Bash({glowcap} apps rooms bot {verb})"));
		rules.push(format!("Bash({glowcap} apps rooms bot {verb} *)"));
	}
	rules
}

/// The sentence the adapter gives as the `message` of a form that asks
/// several questions, each in its own field's `description`.
const ANSWER_EACH: &str = "Please answer the following questions.";

/// Make an `elicitation/create` request's `params` that carry Claude Code's
/// questions read as those questions:
///
/// - Each choice field `question_<n>` names its sibling
///   `question_<n>_custom` as the field a written answer to it goes in, when
///   that sibling is a plain string field.
/// - A form that asks one question asks it in its `message`, so that field
///   loses its `title`, the short tag Claude Code's own screen shows beside
///   the question.
/// - A form that asks several loses a `message` that is [`ANSWER_EACH`],
///   which says nothing the questions do not.
///
/// A form with no such pair is not Claude Code's question and passes
/// through unchanged.
pub fn questions(params: &mut Value) {
	let Some(properties) = params
		.pointer_mut("/requestedSchema/properties")
		.and_then(Value::as_object_mut)
	else {
		return;
	};
	let asked: Vec<String> = properties
		.keys()
		.filter(|field| {
			field
				.strip_prefix("question_")
				.is_some_and(|number| !number.is_empty() && number.bytes().all(|byte| byte.is_ascii_digit()))
		})
		.cloned()
		.collect();
	let paired: Vec<&String> = asked
		.iter()
		.filter(|field| form::pair_written_answer(properties, field, &format!("{field}_custom")))
		.collect();
	match &paired[..] {
		[] => {}
		[only] => {
			if let Some(asked) = properties.get_mut(*only).and_then(Value::as_object_mut) {
				asked.remove("title");
			}
		}
		_ => {
			if params.get("message").and_then(Value::as_str) == Some(ANSWER_EACH) {
				params["message"] = "".into();
			}
		}
	}
}

/// The class a client reads of a turn the adapter failed with an internal
/// `error`, by the `errorKind` in its `data`. An error with no `errorKind`
/// has no class. The adapter fails a sign-in problem with the protocol's own
/// sign-in error itself, so an `authentication_failed` that arrives here is
/// a refusal a new sign-in does not clear, such as a gateway's.
pub fn failure_kind(error: &Value) -> Option<&'static str> {
	Some(match error.pointer("/data/errorKind")?.as_str()? {
		"rate_limit" => "rate_limited",
		"billing_error" | "account_on_hold" => "budget_exceeded",
		"overloaded" => "overloaded",
		"invalid_request" | "model_not_found" => "invalid_request",
		"max_output_tokens" => "context_window_exceeded",
		"authentication_failed" | "verification_required" | "oauth_org_not_allowed" => "policy",
		// `server_error`, `unknown`, `cloud_credential_error`, and any kind
		// Claude Code adds later.
		_ => "provider_error",
	})
}

/// Whether the adapter withholds the mode that skips every check from a
/// process run as `root` with `sandbox` as its `IS_SANDBOX`: only root
/// loses it, and any value but an empty one keeps it, as the adapter reads
/// the variable.
pub fn withholds_skips(root: bool, sandbox: Option<&OsStr>) -> bool {
	root && sandbox.is_none_or(OsStr::is_empty)
}

/// Whether the adapter this process starts withholds the mode that skips
/// every check. The adapter runs as this process's user and inherits its
/// environment.
pub fn skips_withheld_here() -> bool {
	withholds_skips(
		rustix::process::geteuid().is_root(),
		std::env::var_os("IS_SANDBOX").as_deref(),
	)
}

/// Why Claude Code cannot hold a run with `permission` and `extensions` for
/// a bot whose home is `home` and whose actions run `glowcap`, where the
/// adapter withholds the mode that skips every check when `skips_withheld`.
pub fn supports(
	permission: Permission,
	extensions: Extensions,
	home: &Path,
	glowcap: &Path,
	skips_withheld: bool,
) -> Result<(), String> {
	match permission {
		Permission::Safe if extensions == Extensions::Installed => Err(INSTALLED_IS_FULL.into()),
		Permission::Safe => rule_paths(home, glowcap),
		Permission::Full if skips_withheld => Err(ROOT_SKIPS.into()),
		Permission::Full => Ok(()),
	}
}

/// Why the permission rules of a safe run cannot hold the bot's `home` or
/// `glowcap`.
fn rule_paths(home: &Path, glowcap: &Path) -> Result<(), String> {
	rule_path("glowcap path", glowcap)?;
	rule_path("bot directory", home)
}

/// How Claude Code's adapter runs and opens a session with `options`, or
/// why it cannot.
pub fn launch(options: &Options) -> Result<Launch, String> {
	let env = vec![(
		"BASH_DEFAULT_TIMEOUT_MS".into(),
		crate::bot::act::CLAUDE_BASH_DEFAULT_MS.to_string().into(),
	)];
	let launch = |mode, meta: Option<Value>, servers, confined| Launch {
		program: PROGRAM.into(),
		env: env.clone(),
		prepare: Vec::new(),
		mode,
		withheld: if mode == SKIPS {
			SKIPS_WITHHELD
		} else {
			UPDATE_THE_ADAPTER
		},
		meta: meta.map(|options| json!({"claudeCode": {"options": options}})),
		servers,
		forms: Some(questions),
		failures: Some(failure_kind),
		confined,
	};
	if options.check_in {
		let check_in = json!({"tools": [], "persistSession": false, "strictMcpConfig": true,
			"settings": {"disableAllHooks": true}, "settingSources": ["user"], "permissionPrompts": "none",
			"allowDangerouslySkipPermissions": false, "extraArgs": {"safe-mode": null,
			"disable-slash-commands": null, "no-chrome": null, "restricted": null}});
		return Ok(launch(ASKS, Some(check_in), false, true));
	}
	match (options.extensions, options.permission) {
		(Extensions::Installed, Permission::Full) => Ok(launch(SKIPS, None, true, false)),
		(Extensions::Installed, Permission::Safe) => Err(INSTALLED_IS_FULL.into()),
		(Extensions::None, Permission::Full) => {
			let bare = json!({"settingSources": ["user"], "extraArgs": {"safe-mode": null}});
			Ok(launch(SKIPS, Some(bare), false, false))
		}
		(Extensions::None, Permission::Safe) => {
			let (Some(home), Some(glowcap)) = (&options.home, &options.glowcap) else {
				return Err("a safe run names the bot's --home and its --glowcap".into());
			};
			rule_paths(home, glowcap)?;
			let rules = safe_rules(
				&glowcap.to_string_lossy(),
				&home.to_string_lossy(),
				options.inbox.as_ref(),
			);
			let safe = json!({"tools": SAFE_TOOLS, "allowedTools": rules, "disallowedTools": SAFE_DENIED,
				"settingSources": ["user"], "permissionPrompts": "none", "allowDangerouslySkipPermissions": false,
				"extraArgs": {"safe-mode": null, "disable-slash-commands": null}});
			Ok(launch(ASKS, Some(safe), false, true))
		}
	}
}

#[cfg(test)]
mod tests;
