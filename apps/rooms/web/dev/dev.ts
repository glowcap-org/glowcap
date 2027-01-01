#!/usr/bin/env -S deno run -A
/** The process owner behind `zig build rooms-dev`.
 *
 * The build step supplies the `rooms-web` executable, public port, and
 * server arguments. This program starts that backend on an ephemeral loopback
 * port and points Vite at it, or with `--compiled` runs the backend where the
 * given arguments put it, serving its compiled generations itself. Once the backend is ready it
 * starts the dev bots (`bot.ts`), and it retires every process on exit. */
import { fileURLToPath } from "node:url";
import { errorMessage } from "../../lib/error_message.ts";
import { DEV_BOT_NICK, DEV_BOT_ROOM, DevBot, devBotLaunch, SCRIPTED, startDevBots } from "./bot.ts";
import { retire } from "./children.ts";

const webRoot = fileURLToPath(new URL("../", import.meta.url));
const denoConfig = fileURLToPath(new URL("../../deno.json", import.meta.url));
const viteConfig = fileURLToPath(new URL("../vite.config.ts", import.meta.url));
const handledSignals = ["SIGINT", "SIGTERM", "SIGHUP"] as const;

/** Vite in front of a loopback backend at `port`, or with `compiled` a
 * backend that serves its compiled generations itself, with no Vite. */
type DevelopmentLaunch =
	| { compiled: false; web: string; port: number; args: string[] }
	| { compiled: true; web: string; args: string[] };

/** The rooms-web options this front sets itself when it launches the backend. */
const OWNED_BACKEND_OPTIONS = ["--http-bind", "--http-port", "--no-browser-assets"];

export function parseDevelopmentLaunch(given: string[]): DevelopmentLaunch {
	if (given[0] === "--compiled") {
		const [web, ...args] = given.slice(1);
		if (web == null || web.trim() === "") throw new Error("rooms-dev needs the rooms-web executable");
		return { compiled: true, web, args };
	}
	const launch = webAndPort(given);
	// The backend's bind, port, and asset mode are this front's own: it serves
	// the page itself and proxies to a loopback backend, so a value given for
	// them here would be refused as a repeat by rooms-web with no word of why.
	const owned = given.slice(2).find((arg) =>
		OWNED_BACKEND_OPTIONS.some((option) => arg === option || arg.startsWith(`${option}=`))
	);
	if (owned != null) {
		throw new Error(
			`rooms-dev owns the backend's ${owned.split("=")[0]}: it serves the page and proxies to a loopback backend`,
		);
	}
	return { compiled: false, ...launch, args: given.slice(2) };
}

function webAndPort(args: string[]): { web: string; port: number } {
	if (args.length < 2 || args[0]?.trim() === "") {
		throw new Error("rooms-dev needs the rooms-web executable and public port");
	}
	const port = Number(args[1]);
	if (!Number.isInteger(port) || port < 1 || port > 65_535) {
		throw new Error("rooms-dev public port must be an integer from 1 through 65535");
	}
	return { web: args[0], port };
}

/** A value the person gave, as a server argument or as the backend's own
 * `GLOWCAP_ROOMS_<OPTION>` variable, takes precedence over a development
 * default. The backend owns validation, including duplicate flags and endpoint
 * grammar.
 *
 * The backend names one address in its links, in its directory's relay door
 * and to its shared session, and it has to be the one browsers use. That is
 * the address `GLOWCAP_ROOMS_DEV_HTTP_PUBLIC` says a container publishes, or
 * Vite's `port` when Vite serves the page. A backend that serves the page
 * itself has no `port` here, because it already names its own. */
export function developmentBackendArguments(
	args: readonly string[],
	env: (name: string) => string | undefined,
	port: number | null,
): string[] {
	const fallbacks: Record<string, string | undefined> = {
		"http-public": port == null ? undefined : `http://localhost:${port}/`,
		"trace-connect": undefined,
		"trace-publish": undefined,
	};
	const defaults: string[] = [];
	for (const [option, fallback] of Object.entries(fallbacks)) {
		const flag = `--${option}`;
		const variable = option.replaceAll("-", "_").toUpperCase();
		if (args.some((arg) => arg === flag || arg.startsWith(`${flag}=`))) continue;
		// The backend reads an empty variable as absent, so this does too, for
		// the backend's variable and for the development one.
		const given = (name: string) => env(name) || undefined;
		if (given(`GLOWCAP_ROOMS_${variable}`) != null) continue;
		const value = given(`GLOWCAP_ROOMS_DEV_${variable}`) ?? fallback;
		if (value != null) defaults.push(`${flag}=${value}`);
	}
	const owned = port == null ? [] : ["--http-bind=127.0.0.1", "--http-port=0", "--no-browser-assets"];
	return [...owned, ...defaults, ...args];
}

/** The backend's own listener, from the port it announces. Its `web ui` line
 * names the address browsers use, which is this front's. */
export function backendFromOutput(output: string): string | null {
	const match = output.match(/(?:^|\n)ROOMS-WEB-LISTENING (\d+)(?:\r?\n|$)/);
	if (match?.[1] == null) return null;
	const port = Number(match[1]);
	return Number.isInteger(port) && port > 0 && port <= 65_535 ? `http://127.0.0.1:${port}` : null;
}

const VITE_SHUTDOWN_GRACE_MS = 5_000;
// Leave 35 seconds for the shared session, 30 for the directory, 5 for
// HTTP and the relay, and 30 for optional Tor, plus handoff time. The
// ordered process-group wrapper gives all stages time to finish.
const BACKEND_SHUTDOWN_GRACE_MS = 105_000;
const STATUS_BUFFER_BYTES = 64 * 1024;
const STATUS_FLUSH_MS = 2_000;

function terminalStatus() {
	const encoder = new TextEncoder();
	const unavailable = Promise.withResolvers<never>();
	let failure: Error | undefined;
	const report = (error: unknown) => {
		if (failure != null) return;
		failure = new Error(`cannot display Rooms status: ${errorMessage(error)}`, { cause: error });
		unavailable.reject(failure);
	};
	const writer = new WritableStream<Uint8Array>({
		async write(bytes) {
			for (let at = 0; at < bytes.length;) {
				at += await Deno.stdout.write(bytes.subarray(at));
			}
		},
	}, new ByteLengthQueuingStrategy({ highWaterMark: STATUS_BUFFER_BYTES })).getWriter();
	void writer.closed.catch(report);
	return {
		show(line: string) {
			if (failure != null) return;
			const bytes = encoder.encode(line);
			if (bytes.length > (writer.desiredSize ?? 0)) {
				report("standard output is not keeping up");
				return;
			}
			void writer.write(bytes).catch(report);
		},
		unavailable: unavailable.promise,
		async finish() {
			if (failure != null) throw failure;
			// Drop a stalled terminal only after all services have retired.
			let timer: ReturnType<typeof setTimeout> | undefined;
			try {
				await Promise.race([
					writer.close(),
					new Promise<never>((_, reject) => {
						timer = setTimeout(() => reject(new Error("timed out flushing Rooms status")), STATUS_FLUSH_MS);
					}),
				]);
			} finally {
				clearTimeout(timer);
			}
		},
	};
}

async function readBackendStatus(
	stream: ReadableStream<Uint8Array>,
	found: PromiseWithResolvers<string>,
	internal: boolean,
	show: (line: string) => void,
): Promise<void> {
	const reader = stream.getReader();
	const decoder = new TextDecoder();
	let pending = "";
	let backend: string | null = null;
	const read = (line: string) => {
		const announced = backendFromOutput(line);
		if (announced != null) {
			backend = announced;
			if (internal) line = `rooms-dev: web server ${announced} (internal)\n`;
		}
		// Vite starts once the backend has printed its links and says it is
		// ready, so no page loads from a backend that is still starting.
		if (backend != null && line.trimEnd() === "rooms: ready") found.resolve(backend);
		show(line);
	};
	try {
		while (true) {
			const { value, done } = await reader.read();
			if (done) break;
			pending += decoder.decode(value, { stream: true });
			let start = 0;
			for (let end = pending.indexOf("\n"); end >= 0; end = pending.indexOf("\n", start)) {
				read(pending.slice(start, end + 1));
				start = end + 1;
			}
			pending = pending.slice(start);
			if (pending.length > STATUS_BUFFER_BYTES) throw new Error("rooms-web emitted an oversized status line");
		}
		pending += decoder.decode();
		if (pending !== "") read(pending);
	} finally {
		reader.releaseLock();
	}
}

async function run(launch: DevelopmentLaunch, quit: AbortController, stopped: Promise<void>): Promise<void> {
	const bot = devBotLaunch((name) => Deno.env.get(name));
	const backendChild = new Deno.Command(launch.web, {
		args: developmentBackendArguments(
			launch.args,
			(name) => Deno.env.get(name),
			launch.compiled ? null : launch.port,
		),
		stdin: "null",
		stdout: "piped",
		stderr: "inherit",
	}).spawn();
	const backend = Promise.withResolvers<string>();
	const status = terminalStatus();
	const output = readBackendStatus(backendChild.stdout, backend, !launch.compiled, status.show);
	const statusFailed = Promise.race([
		status.unavailable,
		output.then(() => {
			throw new Error("rooms-web closed its startup and status output");
		}),
	]);
	const backendStatus = backendChild.status;
	let viteChild: Deno.ChildProcess | null = null;
	let viteStatus: Promise<Deno.CommandStatus> | null = null;
	const devBots: DevBot[] = [];
	let devBotsStarting: Promise<void> = Promise.resolve();
	const cleanup: unknown[] = [];
	const botStops: Promise<void>[] = [];
	const botRetirementFailed = (error: unknown) => {
		cleanup.push(error);
	};
	const retireBot = (bot: DevBot) => {
		botStops.push(bot.retire().catch(botRetirementFailed));
	};
	let failure: unknown = null;
	try {
		const target = await Promise.race<string | null>([
			backend.promise,
			statusFailed,
			backendStatus.then((result) => {
				throw new Error(`rooms-web exited before its HTTP backend was ready (${result.code})`);
			}),
			stopped.then(() => null),
		]);
		if (target != null && bot != null) {
			// The page serves whether or not the bots come up, so a bot that
			// fails or stops says so and leaves the deployment running.
			const said = (line: string) => {
				if (!quit.signal.aborted) console.error(`rooms-dev: ${line}`);
			};
			devBotsStarting = startDevBots(bot, target, quit.signal, {
				started(started) {
					if (quit.signal.aborted) {
						retireBot(started);
						return;
					}
					devBots.push(started);
					if (started.nick === DEV_BOT_NICK) {
						status.show(`rooms-dev: ${devBotServing(bot.harness)}\n`);
					}
					started.ended.then((why) =>
						said(`${started.nick} stopped because ${why}. Restart rooms-dev to bring it back.`)
					);
				},
				failed(nick, error) {
					said(`${nick} did not start: ${errorMessage(error)}`);
					if (nick === DEV_BOT_NICK) {
						if (bot.crowd) said("Skipped the numbered bots because devbot didn’t start.");
						said(
							"After a reset, run zig build rooms-dev -Drooms-dev-state=<new-directory> without --state or --session-state to start all three stores together.",
						);
					}
				},
				retirementFailed: botRetirementFailed,
			}).then(() => {
				const crowd = devBots.filter((started) => started.nick !== DEV_BOT_NICK).length;
				if (crowd > 0 && !quit.signal.aborted) status.show(`rooms-dev: ${devBotCrowdServing(crowd)}\n`);
			});
		}
		if (target != null && !launch.compiled) {
			viteChild = new Deno.Command(Deno.execPath(), {
				args: ["run", "-A", "--config", denoConfig, "vite", "--configLoader", "native", "--config", viteConfig],
				cwd: webRoot,
				env: {
					GLOWCAP_ROOMS_DEV_BACKEND: target,
					GLOWCAP_ROOMS_DEV_PORT: String(launch.port),
				},
				stdin: "null",
				stdout: "inherit",
				stderr: "inherit",
			}).spawn();
			viteStatus = viteChild.status;
			await Promise.race([
				stopped,
				statusFailed,
				backendStatus.then((result) => {
					throw new Error(`rooms-web exited while Vite was serving (${result.code})`);
				}),
				viteStatus.then((result) => {
					throw new Error(`Vite exited while rooms-web was serving (${result.code})`);
				}),
			]);
		} else if (target != null) {
			await Promise.race([
				stopped,
				statusFailed,
				backendStatus.then((result) => {
					throw new Error(`rooms-web exited while serving (${result.code})`);
				}),
			]);
		}
	} catch (error) {
		failure = error;
	}
	quit.abort();
	// Retire serving bots while interrupted starts retire what they acquired.
	for (const started of devBots) retireBot(started);
	await devBotsStarting;
	await Promise.all(botStops);
	if (viteChild != null && viteStatus != null) {
		try {
			await retire(viteChild, viteStatus, "Vite", VITE_SHUTDOWN_GRACE_MS);
		} catch (error) {
			cleanup.push(error);
		}
	}
	try {
		await retire(backendChild, backendStatus, "rooms-web", BACKEND_SHUTDOWN_GRACE_MS);
	} catch (error) {
		cleanup.push(error);
	}
	try {
		await output;
	} catch (error) {
		if (error !== failure) cleanup.push(error);
	}
	try {
		await status.finish();
	} catch (error) {
		if (error !== failure) cleanup.push(error);
	}
	if (failure != null && cleanup.length > 0) {
		throw new AggregateError([failure, ...cleanup], "rooms-dev failed and cleanup was incomplete");
	}
	if (failure != null) throw failure;
	if (cleanup.length > 0) throw new AggregateError(cleanup, "rooms-dev cleanup was incomplete");
}

/** What rooms-dev says once its bot serves: who to mention, which agent
 * answers, and, for the stand-in, the words that make it work. */
function devBotServing(harness: string): string {
	const where = `dev bot ${DEV_BOT_NICK} is in #${DEV_BOT_ROOM} and answers mentions and direct messages`;
	if (harness !== SCRIPTED) return `${where} with ${harness}`;
	return `${where} with the scripted stand-in agent. Try "@${DEV_BOT_NICK} tour:" for a whole turn, "steps:done", "ask-color:", or "ask-run:notes.txt"`;
}

/** What rooms-dev says once the crowd of `count` numbered stand-in bots has
 * joined beside `devbot`, and how to wake many of them with one line. */
export function devBotCrowdServing(count: number): string {
	const first = `${DEV_BOT_NICK}1`;
	if (count === 1) return `${first} also runs the stand-in agent in #${DEV_BOT_ROOM}`;
	const where = `${first} to ${DEV_BOT_NICK}${count} also run the stand-in agent in #${DEV_BOT_ROOM}`;
	return `${where}. One line wakes several, as in "@${first} @${DEV_BOT_NICK}2 steps:done"`;
}

function reportFailure(error: unknown): void {
	console.error(`rooms-dev: ${errorMessage(error)}`);
	if (error instanceof AggregateError) {
		for (const cause of error.errors) reportFailure(cause);
	}
}

if (import.meta.main) {
	// Own terminal signals before the first child can start, and keep owning
	// them until retirement finishes, including repeated interrupts.
	const quit = new AbortController();
	const stopped = Promise.withResolvers<void>();
	const stop = () => {
		quit.abort();
		stopped.resolve();
	};
	for (const signal of handledSignals) Deno.addSignalListener(signal, stop);
	try {
		await run(parseDevelopmentLaunch(Deno.args), quit, stopped.promise);
	} catch (error) {
		reportFailure(error);
		Deno.exit(1);
	} finally {
		for (const signal of handledSignals) Deno.removeSignalListener(signal, stop);
	}
}
