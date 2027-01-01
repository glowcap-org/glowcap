import { assert, assertEquals } from "@std/assert";
import { fileURLToPath } from "node:url";
import { nonEphemeralPort } from "../../../../bindings/ts/test/ports.ts";

function interruptGroup(child: Deno.ChildProcess, signal: Deno.Signal): void {
	try {
		Deno.kill(-child.pid, signal);
	} catch (error) {
		if (!(error instanceof Deno.errors.NotFound)) throw error;
	}
}

function terminate(child: Deno.ChildProcess): void {
	try {
		child.kill("SIGTERM");
	} catch (error) {
		if (!(error instanceof Deno.errors.NotFound)) throw error;
	}
}

async function waitForFile(path: string): Promise<boolean> {
	const deadline = Date.now() + 5_000;
	while (Date.now() < deadline) {
		try {
			await Deno.stat(path);
			return true;
		} catch (error) {
			if (!(error instanceof Deno.errors.NotFound)) throw error;
		}
		await new Promise((resolve) => setTimeout(resolve, 10));
	}
	return false;
}

async function waitFor(url: string): Promise<Response> {
	const deadline = Date.now() + 15_000;
	let last = "no request attempted";
	while (Date.now() < deadline) {
		try {
			const response = await fetch(url, {
				headers: { accept: "text/html" },
				signal: AbortSignal.timeout(Math.max(1, deadline - Date.now())),
			});
			if (response.ok) return response;
			last = `HTTP ${response.status}`;
			await response.body?.cancel();
		} catch (error) {
			last = error instanceof Error ? error.message : String(error);
		}
		await new Promise((resolve) => setTimeout(resolve, 50));
	}
	throw new Error(`Vite did not serve ${url}: ${last}`);
}

interface BackendFixture {
	root: string;
	executable: string;
	retired: string;
	argumentLog: string;
}

async function createBackendFixture(shutdownExitCode = 0, statusLines = 0): Promise<BackendFixture> {
	const root = await Deno.makeTempDir({ prefix: "glowcap-rooms-vite-dev-" });
	const executable = `${root}/rooms-web-fixture`;
	const retired = `${root}/retired`;
	const argumentLog = `${root}/arguments`;
	const program = `#!/usr/bin/env -S deno run -A
const retired = ${JSON.stringify(retired)};
const argumentLog = ${JSON.stringify(argumentLog)};
await Deno.writeTextFile(argumentLog, Deno.args.join("\\n") + "\\n");
await Deno.writeTextFile(retired + ".owner", String(Deno.ppid));
const stopping = new AbortController();
Deno.addSignalListener("SIGINT", () => Deno.exit(3));
Deno.addSignalListener("SIGTERM", async () => {
	await Deno.writeTextFile(retired + ".starting", "retiring\\n");
	await new Promise((resolve) => setTimeout(resolve, 250));
	await Deno.writeTextFile(retired, "retired\\n");
	Deno.exitCode = ${shutdownExitCode};
	stopping.abort();
});
const server = Deno.serve({
	hostname: "127.0.0.1",
	port: 0,
	signal: stopping.signal,
	onListen: ({ port }) => {
		Deno.writeTextFileSync(retired + ".port", String(port));
		const reached = Deno.args.find((arg) => arg.startsWith("--http-public="))?.slice("--http-public=".length).replace(/\\/$/, "");
		console.log(\`ROOMS-WEB-LISTENING \${port}\\nrooms: serving\\n\\n  web ui           \${reached}\\n\\nrooms: ready\`);
		for (let line = 0; line < ${statusLines}; line++) console.log("status ".repeat(1_024));
	},
}, (request) => {
	const url = new URL(request.url);
	if (url.pathname === "/locator") return new Response("ocapn://development.fixture\\n");
	if (url.pathname === "/link-preview") {
		return Response.json({ host: request.headers.get("host"), origin: request.headers.get("origin") });
	}
	return new Response("fixture\\n");
});
await server.finished;
`;
	await Deno.writeTextFile(executable, program);
	await Deno.chmod(executable, 0o700);
	return { root, executable, retired, argumentLog };
}

// The fixture group can outlive the Deno test runner's group deadline. Give
// its controller a watchdog that uses the same stop path as the test, with
// enough grace for Vite and the fixture's backend. A watchdog stop fails the
// test even if the controller retires its children successfully.
const fixtureController = `
import importlib.util, os, signal, sys

spec = importlib.util.spec_from_file_location("service_group", sys.argv[1])
service = importlib.util.module_from_spec(spec)
spec.loader.exec_module(service)
service.ORDERED_GRACE_S = 7.0
timed_out = False

def stop_fixture(_signum, _frame):
    global timed_out
    timed_out = True
    os.kill(os.getpid(), signal.SIGTERM)

signal.signal(signal.SIGALRM, stop_fixture)
signal.alarm(18)
status = service.main(sys.argv[2:])
signal.alarm(0)
if timed_out:
    print("rooms-dev test fixture exceeded its deadline", file=sys.stderr)
    sys.exit(124)
sys.exit(status)
`;

function startDevelopment(
	fixture: BackendFixture,
	port: number,
	env: Record<string, string> = {},
	captureStdout = true,
) {
	const repository = new URL("../../../../", import.meta.url);
	// Each scene names every Rooms variable its front reads. One the caller's
	// shell or container exports would otherwise decide what the scene proves.
	const ambient = Object.fromEntries(
		Object.entries(Deno.env.toObject()).filter(([name]) => !name.startsWith("GLOWCAP_ROOMS_")),
	);
	const child = new Deno.Command("python3", {
		args: [
			"-B",
			"-c",
			fixtureController,
			fileURLToPath(new URL(".devcontainer/bin/service-group.py", repository)),
			"--ordered",
			Deno.execPath(),
			"run",
			"-A",
			`--config=${fileURLToPath(new URL("apps/rooms/deno.json", repository))}`,
			fileURLToPath(new URL("apps/rooms/web/dev/dev.ts", repository)),
			fixture.executable,
			String(port),
		],
		cwd: fixture.root,
		clearEnv: true,
		// The test signals this foreground group, and its own controller owns
		// teardown even if the test runner reaches its deadline first.
		detached: true,
		// The scenes prove the front and its backend, so they run no dev bot.
		env: { ...ambient, GLOWCAP_ROOMS_DEV_HOST: "127.0.0.1", GLOWCAP_ROOMS_DEV_BOT: "none", ...env },
		stdin: "null",
		stdout: "piped",
		stderr: "piped",
	}).spawn();
	const stdout = captureStdout ? new Response(child.stdout).text() : Promise.resolve("");
	const stderr = new Response(child.stderr).text();
	let ended = false;
	const status = child.status.finally(() => {
		ended = true;
	});
	const close = async () => {
		if (!ended) terminate(child);
		await status;
		await Promise.all([stdout, stderr]);
		if (!captureStdout) await child.stdout.cancel();
		await Deno.remove(fixture.root, { recursive: true });
	};
	return { child, status, stdout, stderr, close };
}

Deno.test("rooms-dev serves source modules and finishes retirement across repeated signals", async () => {
	const fixture = await createBackendFixture();
	const port = nonEphemeralPort();
	const { child, status, stdout, stderr, close } = startDevelopment(fixture, port, {
		GLOWCAP_ROOMS_DEV_TRACE_CONNECT: "wss://trace.example/captp",
		GLOWCAP_ROOMS_DEV_TRACE_PUBLISH: "wss://trace.example/publish",
	});
	try {
		const page = await waitFor(`http://127.0.0.1:${port}/room/development`);
		const html = await page.text();
		assert(html.includes("@react-refresh"), "the page did not receive the React Fast Refresh preamble");
		assert(
			html.includes('dataset.roomsWasm="/rooms_browser_bg.wasm"'),
			"the page did not receive its development Wasm route",
		);

		const script = await fetch(`http://127.0.0.1:${port}/page.js`);
		assertEquals(script.status, 200);
		assert((await script.text()).includes("main.tsx"), "Vite did not serve the shared page entry");
		const ground = await fetch(`http://127.0.0.1:${port}/ground.js`);
		assertEquals(ground.status, 200);
		await ground.text();
		const main = await fetch(`http://127.0.0.1:${port}/main.tsx`);
		assertEquals(main.status, 200);
		const startup = await main.text();
		assert(startup.includes("createScreen("), "Vite did not serve the page startup");
		assert(!startup.includes("Promise<void>"), "Vite did not transform the page startup");
		assert(
			!startup.includes("import.meta.hot.accept"),
			"page startup must reload instead of opening a second Host",
		);
		const setup = await fetch(`http://127.0.0.1:${port}/setup/SessionSetup.tsx`);
		assertEquals(setup.status, 200);
		assert((await setup.text()).includes("import.meta.hot.accept"), "component edits must retain Fast Refresh");

		for (
			const [path, symbol] of [
				["mark/live.ts", "start"],
				["mycelium/live.ts", "startMycelium"],
				["gpu/device.ts", "keepOnPageDevice"],
			]
		) {
			const shared = fileURLToPath(new URL(`../../../../ui/${path}`, import.meta.url));
			const module = await fetch(`http://127.0.0.1:${port}/@fs${shared}`);
			assertEquals(module.status, 200, `shared UI module ${path} must be served during development`);
			assert((await module.text()).includes(symbol), `shared UI module ${path} was not transformed`);
		}

		const wasm = await fetch(`http://127.0.0.1:${port}/rooms_browser_bg.wasm`);
		assertEquals(wasm.status, 200);
		assertEquals(wasm.headers.get("content-type"), "application/wasm");
		const etag = wasm.headers.get("etag");
		assert(etag, "the development Wasm route did not retain Vite's cache validator");
		await wasm.body?.cancel();
		const unchanged = await fetch(`http://127.0.0.1:${port}/rooms_browser_bg.wasm`, {
			headers: { "if-none-match": etag },
		});
		assertEquals(unchanged.status, 304);
		assertEquals(await unchanged.text(), "");

		const locator = await fetch(`http://127.0.0.1:${port}/locator`);
		assertEquals(await locator.text(), "ocapn://development.fixture\n");

		// The page and `/ui-version` name one build, the Wasm application's, so
		// an open page reloads only when the application's bytes change.
		const version = (await (await fetch(`http://127.0.0.1:${port}/ui-version`)).text()).trim();
		assert(/^vite-development-[0-9a-f]{16}$/.test(version), `the development build is unnamed: ${version}`);
		assert(
			html.includes(`dataset.uiBuild=${JSON.stringify(version)}`),
			"the page and /ui-version name different builds",
		);

		const origin = `http://127.0.0.1:${port}`;
		const preview = await fetch(`${origin}/link-preview?url=https://example.test`, {
			headers: { origin },
		});
		assertEquals(await preview.json(), { host: `127.0.0.1:${port}`, origin });

		interruptGroup(child, "SIGINT");
		const retiring = await waitForFile(`${fixture.retired}.starting`);
		if (retiring) interruptGroup(child, "SIGTERM");
		const result = await status;
		const output = await stdout;
		const errors = await stderr;
		const launchArguments = await Deno.readTextFile(fixture.argumentLog);
		let backendRetired = false;
		try {
			backendRetired = (await Deno.readTextFile(fixture.retired)).trim() === "retired";
		} catch {
			// The assertion below owns the missing marker.
		}
		assert(retiring, `the front must start backend retirement after Ctrl-C:\n${output}\n${errors}`);
		assertEquals(result.code, 0, `rooms-dev failed:\n${output}\n${errors}`);
		assert(
			!`${output}\n${errors}`.includes("Pre-transform error"),
			`nested page assets failed Vite's warm-up:\n${output}\n${errors}`,
		);
		assert(
			/(^|\n)rooms-dev: web server http:\/\/127\.0\.0\.1:\d+ \(internal\)\n/.test(output),
			"rooms-dev did not label its internal listener",
		);
		assert(!output.includes("ROOMS-WEB-LISTENING"), "rooms-dev announced the internal listener as its own");
		assert(
			output.includes(`  web ui           http://localhost:${port}\n`),
			"the backend was not told the address browsers reach this front at",
		);
		assert(
			launchArguments.includes("--no-browser-assets\n"),
			"rooms-dev loaded an unused production asset generation",
		);
		assert(launchArguments.includes("--trace-connect=wss://trace.example/captp\n"));
		assert(launchArguments.includes("--trace-publish=wss://trace.example/publish\n"));
		assert(!launchArguments.includes("--prepared\n"), "rooms-dev launched the production publisher");
		assert(backendRetired, "rooms-dev did not retire its web server");
	} finally {
		await close();
	}
});

Deno.test("rooms-dev retires its web server when Vite cannot take the public port", async () => {
	const fixture = await createBackendFixture();
	const occupied = Deno.listen({ hostname: "127.0.0.1", port: 0 });
	const port = (occupied.addr as Deno.NetAddr).port;
	const { status, stdout, stderr, close } = startDevelopment(fixture, port);
	try {
		const result = await status;
		const output = await stdout;
		const errors = await stderr;
		assertEquals(result.code, 1, `rooms-dev unexpectedly survived an occupied port:\n${output}\n${errors}`);
		assert(
			errors.includes("Vite exited while rooms-web was serving"),
			`rooms-dev hid the Vite failure:\n${errors}`,
		);
		assertEquals((await Deno.readTextFile(fixture.retired)).trim(), "retired");
	} finally {
		occupied.close();
		await close();
	}
});

Deno.test("rooms-dev retires its backend when the status output closes", async () => {
	const fixture = await createBackendFixture();
	// Close the operating-system descriptor while the backend stays alive.
	// Deno's stdout resource wrapper does not close the inherited descriptor.
	await Deno.writeTextFile(
		fixture.executable,
		`#!/usr/bin/env python3
import os, signal
from pathlib import Path
retired = Path(${JSON.stringify(fixture.retired)})
# The front sends SIGTERM the moment it sees the close. Blocked, the signal
# stays pending for sigwait. A handler with signal.pause() loses one that
# lands between the close and the pause, and the front waits out its grace.
signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGTERM})
os.close(1)
signal.sigwait({signal.SIGTERM})
retired.write_text("retired\\n")
`,
	);
	const { status, stderr, close } = startDevelopment(fixture, nonEphemeralPort());
	try {
		const result = await status;
		assertEquals(result.code, 1);
		assertEquals(
			await Deno.readTextFile(fixture.retired),
			"retired\n",
			"the output failure must retire the backend before exit",
		);
		const errors = await stderr;
		assert(errors.includes("rooms-web closed its startup and status output"), errors);
	} finally {
		await close();
	}
});

Deno.test("rooms-dev reports a backend failure during retirement", async () => {
	const fixture = await createBackendFixture(7);
	const port = nonEphemeralPort();
	const { child, status, stderr, close } = startDevelopment(fixture, port);
	try {
		const response = await waitFor(`http://127.0.0.1:${port}/locator`);
		assertEquals(await response.text(), "ocapn://development.fixture\n");
		terminate(child);
		const result = await status;
		const errors = await stderr;
		assertEquals(await Deno.readTextFile(fixture.retired), "retired\n");
		assertEquals(result.code, 1, `rooms-dev hid the backend exit status:\n${errors}`);
		assert(/rooms-web[^\n]*\bexit(?:ed)?\b[^\n]*\b7\b/.test(errors), errors);
	} finally {
		await close();
	}
});

Deno.test("rooms-dev reports a session failure while a bot startup is cancelled", async () => {
	const fixture = await createBackendFixture();
	const session = `${fixture.root}/rooms-session-fixture`;
	const starting = `${session}.starting`;
	await Deno.writeTextFile(
		session,
		`#!/usr/bin/env python3
import signal
from pathlib import Path
from time import sleep

signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGTERM})
Path(${JSON.stringify(starting)}).touch()
signal.sigwait({signal.SIGTERM})
sleep(0.1)
assert not Path(${JSON.stringify(fixture.retired + ".starting")}).exists(), "backend stopped before the bot session"
raise SystemExit(17)
`,
	);
	await Deno.chmod(session, 0o700);
	const { child, status, stderr, close } = startDevelopment(fixture, nonEphemeralPort(), {
		GLOWCAP_ROOMS_DEV_BOT: "scripted",
		GLOWCAP_ROOMS_SESSION_BIN: session,
		GLOWCAP_ROOMS_DEV_BOT_BIN: session,
		GLOWCAP_ROOMS_DEV_BOT_STATE: `${fixture.root}/bot`,
	});
	try {
		assert(await waitForFile(starting), "the bot's session must acquire a process before Ctrl-C");
		interruptGroup(child, "SIGINT");
		const result = await status;
		const errors = await stderr;
		assertEquals(await Deno.readTextFile(fixture.retired), "retired\n");
		assertEquals(result.code, 1, `rooms-dev hid the interrupted session's failure:\n${errors}`);
		assert(errors.includes("devbot's session exited during shutdown (17)"), errors);
	} finally {
		await close();
	}
});

Deno.test("rooms-dev retires its backend when the terminal stops reading status", async () => {
	const fixture = await createBackendFixture(0, 256);
	const { status, stderr, close } = startDevelopment(fixture, nonEphemeralPort(), {}, false);
	try {
		const result = await status;
		const errors = await stderr;
		assertEquals(result.code, 1, errors);
		assert(errors.includes("cannot display Rooms status: standard output is not keeping up"), errors);
		assertEquals(await Deno.readTextFile(fixture.retired), "retired\n");
	} finally {
		await close();
	}
});

Deno.test("rooms-dev releases a live backend listener after its supervisor is killed", async () => {
	const fixture = await createBackendFixture();
	const port = nonEphemeralPort();
	const { status, stderr, close } = startDevelopment(fixture, port);
	try {
		const response = await waitFor(`http://127.0.0.1:${port}/locator`);
		await response.body?.cancel();
		const supervisor = Number(await Deno.readTextFile(`${fixture.retired}.owner`));
		const backendPort = Number(await Deno.readTextFile(`${fixture.retired}.port`));
		Deno.kill(supervisor, "SIGKILL");
		const result = await status;
		const errors = await stderr;
		assertEquals(result.code, 1, errors);
		assert(errors.includes("ending processes left by the ordered service"), errors);
		const listener = Deno.listen({ hostname: "127.0.0.1", port: backendPort });
		listener.close();
	} finally {
		await close();
	}
});
