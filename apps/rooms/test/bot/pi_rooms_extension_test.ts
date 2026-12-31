// The Pi extension the bot prepares registers the Rooms tool server from its environment and trims a
// tool list that has not caught up with the turn. Pi's package is replaced by test/support/pi_sdk.ts, and
// the extension is the committed file the bot embeds.
import rooms from "../../rust/product/src/bin/rooms-bot/adapter/pi/rooms-mcp.js";
import { createMcpExtension, installed } from "../support/pi_sdk.ts";
import { assert, assertEquals } from "../support/assert.ts";

const REGISTRATION = {
	name: "glowcap_rooms",
	command: "/opt/glowcap",
	args: ["apps", "rooms", "bot", "mcp"],
	timeout: 140,
	isolated: false,
};

interface Handler {
	(event: { prompt: string; systemPromptOptions: { selectedTools: string[] } }): Promise<void>;
}

/** A Pi API that records what the extension registers and hands it `listed` as Pi's tool list. */
function stubPi(listed: string[]) {
	const calls: string[] = [];
	const registered: [string, unknown][] = [];
	const pi = {
		calls,
		registered,
		handlers: new Map<string, Handler>(),
		registerMcpServer(name: string, config: unknown) {
			pi.calls.push("register");
			pi.registered.push([name, config]);
		},
		on(event: string, handler: Handler) {
			pi.handlers.set(event, handler);
		},
		getAllTools: () => listed.map((name) => ({ name })),
	};
	return pi;
}

async function withEnvironment(values: Record<string, string>, run: () => void | Promise<void>) {
	const before = Object.fromEntries(Object.keys(values).map((name) => [name, Deno.env.get(name)]));
	for (const [name, value] of Object.entries(values)) Deno.env.set(name, value);
	try {
		await run();
	} finally {
		for (const [name, value] of Object.entries(before)) {
			if (value === undefined) Deno.env.delete(name);
			else Deno.env.set(name, value);
		}
	}
}

async function turnFile(tools: string[]): Promise<string> {
	const path = await Deno.makeTempFile({ suffix: ".json" });
	await Deno.writeTextFile(path, JSON.stringify({ tools, generation: "g" }));
	return path;
}

Deno.test("the extension registers the Rooms server with the command and arguments the bot passed", async () => {
	const pi = stubPi([]);
	await withEnvironment({ GLOWCAP_ROOMS_MCP: JSON.stringify(REGISTRATION) }, () => rooms(pi));
	assertEquals(pi.registered, [[
		"glowcap_rooms",
		{ command: "/opt/glowcap", args: ["apps", "rooms", "bot", "mcp"], exposure: "direct", timeout: 140 },
	]]);
	assert(pi.handlers.has("before_agent_start"), "the extension watches each prompt");
});

Deno.test("the stand-in offers the one entry point the extension imports", () => {
	assertEquals(typeof createMcpExtension, "function");
});

Deno.test("an isolated run installs Pi's empty client before it registers the server", async () => {
	const pi = stubPi([]);
	installed.length = 0;
	await withEnvironment({ GLOWCAP_ROOMS_MCP: JSON.stringify({ ...REGISTRATION, isolated: true }) }, () => rooms(pi));
	assertEquals(pi.calls, ["isolated client", "register"]);
	const [options] = installed as [{ loadConfig(): unknown }];
	assertEquals(options.loadConfig(), { servers: [], errors: [], autoEnableCodemode: false });
});

Deno.test("an environment without a registration registers nothing", async () => {
	const pi = stubPi([]);
	await withEnvironment({ GLOWCAP_ROOMS_MCP: "null" }, () => rooms(pi));
	assertEquals(pi.calls, []);
});

Deno.test("a Pi without the MCP API says so on standard error and registers nothing", async () => {
	const pi = stubPi([]);
	const withoutApi = { ...pi, registerMcpServer: undefined };
	const lines: string[] = [];
	const error = console.error;
	console.error = (line: string) => lines.push(line);
	try {
		await withEnvironment({ GLOWCAP_ROOMS_MCP: JSON.stringify(REGISTRATION) }, () => rooms(withoutApi));
	} finally {
		console.error = error;
	}
	assertEquals(lines.length, 1);
	assert(lines[0].includes("registerMcpServer") && lines[0].includes("Rooms shell commands"), lines[0]);
	assertEquals(pi.calls, []);
	assertEquals(withoutApi.handlers.size, 0);
});

Deno.test("a tool list that never catches up with the turn loses the Rooms tools for that prompt", async () => {
	const file = await turnFile(["say"]);
	const pi = stubPi(["mcp__glowcap_rooms__members"]);
	const event = { prompt: "hello", systemPromptOptions: { selectedTools: ["mcp__glowcap_rooms__members", "read"] } };
	try {
		await withEnvironment(
			{ GLOWCAP_ROOMS_MCP: JSON.stringify(REGISTRATION), GLOWCAP_ROOMS_TURN_FILE: file },
			async () => {
				rooms(pi);
				await pi.handlers.get("before_agent_start")?.(event);
			},
		);
	} finally {
		await Deno.remove(file);
	}
	assertEquals(event.systemPromptOptions.selectedTools, ["read"]);
});

Deno.test("a tool list that matches the turn keeps the Rooms tools, whatever the tool names' punctuation", async () => {
	const file = await turnFile(["say", "task-checkpoint"]);
	const pi = stubPi(["mcp__glowcap_rooms__task_checkpoint", "mcp__glowcap_rooms__say"]);
	const event = { prompt: "hello", systemPromptOptions: { selectedTools: ["mcp__glowcap_rooms__say", "read"] } };
	try {
		await withEnvironment(
			{ GLOWCAP_ROOMS_MCP: JSON.stringify(REGISTRATION), GLOWCAP_ROOMS_TURN_FILE: file },
			async () => {
				rooms(pi);
				await pi.handlers.get("before_agent_start")?.(event);
			},
		);
	} finally {
		await Deno.remove(file);
	}
	assertEquals(event.systemPromptOptions.selectedTools, ["mcp__glowcap_rooms__say", "read"]);
});
