// The tool server of one Pi session. The Pi plug of the bot's own adapter
// writes this file beside the conversation's sessions and passes the
// server's registration in GLOWCAP_ROOMS_MCP as JSON: name, command, args,
// timeout, isolated.
import { readFileSync } from "node:fs";
import * as sdk from "@earendil-works/pi-coding-agent";

// A Pi without the MCP API gives its bot no Rooms tools, so say why once.
function unavailable(api) {
	console.error(`This Pi has no ${api}, so the agent has no Rooms tools and uses the Rooms shell commands.`);
}

export default async function (pi) {
	const server = JSON.parse(process.env.GLOWCAP_ROOMS_MCP ?? "null");
	if (!server || process.argv.includes("--no-tools")) return;
	if (!pi.registerMcpServer) return unavailable("pi.registerMcpServer");
	// An isolated run loads no installed server. Give Pi's client an empty configuration.
	if (server.isolated) {
		if (!sdk.createMcpExtension) return unavailable("createMcpExtension");
		sdk.createMcpExtension({
			loadConfig: () => ({ servers: [], errors: [], autoEnableCodemode: false }),
		})(pi);
	}
	pi.registerMcpServer(server.name, {
		command: server.command,
		args: server.args,
		exposure: "direct",
		timeout: server.timeout,
	});
	// A parked session may still have the previous list when the next prompt
	// arrives. Give the MCP watcher one bounded chance per stale list.
	const prefix = `mcp__${server.name}__`;
	const flat = (name) => name.replace(/[^A-Za-z0-9]/g, "_");
	let timedOut;
	pi.on("before_agent_start", async (event) => {
		const file = process.env.GLOWCAP_ROOMS_TURN_FILE;
		if (!file || !pi.getAllTools || !event.prompt) return;
		let turn;
		try {
			turn = JSON.parse(readFileSync(file, "utf8"));
		} catch {
			// No readable turn file means no turn offers a tool.
		}
		const offered = (turn?.tools ?? []).map(flat).sort().join();
		const listed = () =>
			pi.getAllTools()
				.filter((tool) => tool.name.startsWith(prefix) && tool.exposure !== "hidden")
				.map((tool) => flat(tool.name.slice(prefix.length)))
				.sort()
				.join();
		const deadline = performance.now() + 750;
		while (offered) {
			const observed = listed();
			if (observed === offered) {
				timedOut = undefined;
				return;
			}
			if (observed === timedOut || performance.now() >= deadline) {
				timedOut = observed;
				break;
			}
			await new Promise((resolve) => setTimeout(resolve, 20));
		}
		const options = event.systemPromptOptions;
		if (options?.selectedTools) {
			options.selectedTools = options.selectedTools.filter((name) => !name.startsWith(prefix));
		}
	});
}
