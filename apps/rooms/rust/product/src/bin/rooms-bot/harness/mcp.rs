//! A process-local Rooms server. The server reads the live turn file from
//! its environment on every call. No route or credential enters a command
//! line, the agent's project, or its installed configuration.
use super::{Invocation, Stdin};
use crate::bot::act;
use serde_json::{Value, json};
use std::{ffi::OsString, path::Path};

impl Invocation {
	/// Run the process with the turn's environment, and let its thread repeat
	/// that environment to the servers it registers.
	pub fn carry_turn(&mut self, environment: Vec<(OsString, OsString)>) {
		if let Stdin::Thread { thread, .. } = &mut self.stdin {
			thread.carry_environment(&environment);
		}
		self.env.extend(environment);
	}
}

// Leave room for the command to return its receipt after its own budget.
const TIMEOUT_SECONDS: u64 = act::VERB_BUDGET_MS / 1_000 + 20;
const NAME: &str = "glowcap_rooms";
const ARGS: [&str; 4] = ["apps", "rooms", "bot", "mcp"];

#[derive(Clone)]
pub(crate) struct Server(String);

impl Server {
	pub fn new(glowcap: &Path) -> Option<Self> {
		if !glowcap.is_absolute() {
			return None;
		}
		Some(Self(glowcap.to_str()?.to_owned()))
	}

	/// ACP's stdio registration. An adapter may start the server without its
	/// own environment, so the turn's variables travel in the registration.
	/// ACP carries text, so a value that is not UTF-8 refuses with its name.
	pub fn acp(&self, environment: &[(OsString, OsString)]) -> Result<Value, &'static str> {
		let mut env = Vec::new();
		for name in act::TURN_ENVIRONMENT {
			if let Some((_, value)) = environment.iter().find(|(key, _)| key == name) {
				env.push(json!({"name": name, "value": value.to_str().ok_or(name)?}));
			}
		}
		Ok(json!({"type":"stdio", "name": NAME, "command": self.0, "args": ARGS, "env": env}))
	}

	/// Codex forwards an allowlist of environment names to stdio servers.
	/// Only add this entry to the isolated CODEX_HOME used for this run.
	pub fn codex(&self) -> String {
		let env = act::TURN_ENVIRONMENT;
		let command = super::codex::toml_string(&self.0);
		format!(
			"mcp_servers.{NAME}={{command={command},args={},env_vars={},tool_timeout_sec={TIMEOUT_SECONDS}}}",
			json!(ARGS),
			json!(env)
		)
	}

	/// Pi loads explicit extensions even with discovery off. In that mode
	/// use the SDK's empty configuration so no installed servers can connect.
	/// Installed mode adds just the registration to Pi's existing client.
	pub fn pi(&self, extensions: super::Extensions) -> String {
		let config = json!({"command": self.0, "args": ARGS, "exposure": "direct", "timeout": TIMEOUT_SECONDS});
		let isolated = extensions == super::Extensions::None;
		format!(
			r#"import {{ readFileSync }} from "node:fs"
import * as sdk from "@earendil-works/pi-coding-agent"
export default function(pi) {{
  if (!pi.registerMcpServer || process.argv.includes("--no-tools")) return
  if ({isolated}) {{
    if (!sdk.createMcpExtension) return
    sdk.createMcpExtension({{ loadConfig: () => ({{ servers: [], errors: [], autoEnableCodemode: false }}) }})(pi)
  }}
  pi.registerMcpServer("{NAME}", {config})
  // A parked session may still have the previous list when the next prompt
  // arrives. Give the MCP watcher one bounded chance per stale generation.
  let timedOut
  pi.on("before_agent_start", async (event) => {{
    const file = process.env.GLOWCAP_ROOMS_TURN_FILE
    if (!file || !pi.getAllTools || !event.prompt) return
    let turn
    try {{ turn = JSON.parse(readFileSync(file, "utf8")) }} catch {{}}
    const prefix = "mcp__{NAME}__"
    const deadline = performance.now() + 750
    while (turn?.generation && turn.tools?.length) {{
      const current = pi.getAllTools().filter(t => t.name.startsWith(prefix) && t.exposure !== "hidden")
      const observed = current[0]?.parameters?.properties?.turn?.enum?.[0] ?? null
      if (observed === turn.generation) {{
        timedOut = undefined
        return
      }}
      if (observed === timedOut || performance.now() >= deadline) {{
        timedOut = observed
        break
      }}
      await new Promise(resolve => setTimeout(resolve, 20))
    }}
    const options = event.systemPromptOptions
    if (options?.selectedTools) options.selectedTools = options.selectedTools.filter(name => !name.startsWith(prefix))
  }})
}}
"#
		)
	}
}
