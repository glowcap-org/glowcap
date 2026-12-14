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
use super::{
	Options,
	published::{Launch, UPDATE_THE_ADAPTER},
};
use crate::bot::harness::{Extensions, Permission};
use serde_json::{Value, json};
use std::path::Path;

/// The program of the adapter, found on `PATH`.
pub const PROGRAM: &str = "claude-agent-acp";

/// The tools a safe run offers. Each is limited by an allow rule below.
const SAFE_TOOLS: [&str; 4] = ["Read", "Write", "Edit", "Bash"];
/// What a safe run may never write, even inside its working directory: the
/// project settings a later run would otherwise read.
const SAFE_DENIED: [&str; 2] = ["Write(./.claude/**)", "Edit(./.claude/**)"];

/// The mode that asks before each tool the rules do not allow, and the mode
/// that skips every check.
const ASKS: &str = "default";
const SKIPS: &str = "bypassPermissions";

/// What the operator can do when the adapter withholds the mode that skips
/// every check. For the other mode it is [`UPDATE_THE_ADAPTER`].
const SKIPS_WITHHELD: &str = "Claude Code skips permission checks only for a user other than root, and only when \
	its settings allow that mode, so run the bot as another user or allow the mode";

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
fn safe_rules(glowcap: &str, home: &str, inbox: Option<&Path>) -> Vec<String> {
	let mut rules = Vec::new();
	for tool in ["Read", "Write", "Edit"] {
		rules.push(format!("{tool}(./**)"));
	}
	for tool in ["Read", "Write", "Edit"] {
		rules.push(format!("{tool}(/{home}/**)"));
	}
	if let Some(inbox) = inbox {
		rules.push(format!("Read(/{}/**)", inbox.display()));
	}
	for verb in crate::bot::act::Verb::ALL.map(crate::bot::act::Verb::name) {
		rules.push(format!("Bash({glowcap} apps rooms bot {verb})"));
		rules.push(format!("Bash({glowcap} apps rooms bot {verb} *)"));
	}
	rules
}

/// Why Claude Code cannot hold a run with `permission` and `extensions` for
/// a bot whose home is `home` and whose actions run `glowcap`.
pub fn supports(permission: Permission, extensions: Extensions, home: &Path, glowcap: &Path) -> Result<(), String> {
	if extensions == Extensions::Installed && permission == Permission::Safe {
		return Err(INSTALLED_IS_FULL.into());
	}
	if permission == Permission::Safe {
		rule_path("glowcap path", glowcap)?;
		rule_path("bot directory", home)?;
	}
	Ok(())
}

/// How Claude Code's adapter runs and opens a session with `options`, or
/// why it cannot.
pub fn launch(options: &Options) -> Result<Launch, String> {
	let env = vec![(
		"BASH_DEFAULT_TIMEOUT_MS".into(),
		crate::bot::act::CLAUDE_BASH_DEFAULT_MS.to_string().into(),
	)];
	let launch = |mode, meta: Option<Value>, servers| Launch {
		program: PROGRAM,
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
	};
	if options.check_in {
		let check_in = json!({"tools": [], "persistSession": false, "strictMcpConfig": true,
			"settings": {"disableAllHooks": true}, "settingSources": ["user"], "permissionPrompts": "none",
			"allowDangerouslySkipPermissions": false, "extraArgs": {"safe-mode": null,
			"disable-slash-commands": null, "no-chrome": null, "restricted": null}});
		return Ok(launch(ASKS, Some(check_in), false));
	}
	match (options.extensions, options.permission) {
		(Extensions::Installed, Permission::Full) => Ok(launch(SKIPS, None, true)),
		(Extensions::Installed, Permission::Safe) => Err(INSTALLED_IS_FULL.into()),
		(Extensions::None, Permission::Full) => {
			let bare = json!({"settingSources": ["user"], "extraArgs": {"safe-mode": null}});
			Ok(launch(SKIPS, Some(bare), false))
		}
		(Extensions::None, Permission::Safe) => {
			let (Some(home), Some(glowcap)) = (&options.home, &options.glowcap) else {
				return Err("a safe run names the bot's --home and its --glowcap".into());
			};
			supports(options.permission, options.extensions, home, glowcap)?;
			let rules = safe_rules(
				&glowcap.to_string_lossy(),
				&home.to_string_lossy(),
				options.inbox.as_deref(),
			);
			let safe = json!({"tools": SAFE_TOOLS, "allowedTools": rules, "disallowedTools": SAFE_DENIED,
				"settingSources": ["user"], "permissionPrompts": "none", "allowDangerouslySkipPermissions": false,
				"extraArgs": {"safe-mode": null, "disable-slash-commands": null}});
			Ok(launch(ASKS, Some(safe), false))
		}
	}
}

#[cfg(test)]
mod tests;
