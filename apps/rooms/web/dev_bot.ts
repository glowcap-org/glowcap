/** The bots `zig build rooms-dev` keeps in its rooms, so an agent's turns,
 * their cards, and its session view are there to try with nothing to set up.
 *
 * Each is a member like any other: a durable session of its own under
 * `.local/.state/rooms-dev-bot`, which joins `#general`, takes every room
 * invitation, and answers mentions and direct messages through `rooms-bot`.
 * `devbot` runs the scripted stand-in the bot's own tests run, unless
 * `-Ddev-bot=<harness>` names a real agent. A crowd of numbered bots beside
 * it (`-Ddev-bot-crowd=<n>`) always runs the stand-in, so a room with many
 * bots costs no agent time. A session's use link passes from the session to
 * its bot on a pipe and is never printed. */
import { errorMessage } from "../lib/error_message.ts";
import { retire } from "./dev_children.ts";

/** The nickname and room `devbot` takes in every development deployment. */
export const DEV_BOT_NICK = "devbot";
export const DEV_BOT_ROOM = "general";
/** The harness of the scripted agent the bots run unless the build names
 * another. */
export const SCRIPTED = "scripted";
/** The most numbered bots a deployment keeps beside `devbot`. Each runs a
 * session and a bot process. */
export const DEV_BOT_CROWD_MAX = 50;
const SESSION_LISTENING = "ROOMS-SESSION-LISTENING ";
const SESSION_READY_MS = 30_000;
const BOT_SHUTDOWN_GRACE_MS = 35_000;
/** How many crowd bots join at once, so a large crowd does not flood the
 * deployment's directory while it starts. */
const STARTING_AT_ONCE = 4;
const SESSION_SHUTDOWN_GRACE_MS = 35_000;

export interface DevBotLaunch {
	/** The `rooms-session` executable the bot's session runs as. */
	session: string;
	/** The test-support `rooms-bot`, installed beside the stand-in agent. */
	bot: string;
	/** Where the session's and the bot's directories live. */
	state: string;
	/** The agent `devbot` runs. */
	harness: string;
	/** How many numbered stand-in bots join beside `devbot`. */
	crowd: number;
}

/** One dev bot: the nickname it joins under, where its session and bot keep
 * their state, and the agent it runs. */
export interface DevBotMember {
	nick: string;
	state: string;
	harness: string;
}

/** The dev bots the build step asks for, or null when `GLOWCAP_ROOMS_DEV_BOT`
 * is `none`. Any other value is `devbot`'s harness, and the build supplies
 * the executables, the state directory, and the crowd's size beside it. An
 * unset crowd is none, and a size that is not a whole number up to
 * `DEV_BOT_CROWD_MAX` is refused. */
export function devBotLaunch(env: (name: string) => string | undefined): DevBotLaunch | null {
	const harness = env("GLOWCAP_ROOMS_DEV_BOT") || SCRIPTED;
	if (harness === "none") return null;
	const asked = env("GLOWCAP_ROOMS_DEV_BOT_CROWD") || "0";
	const crowd = /^\d{1,3}$/.test(asked) ? Number(asked) : Number.NaN;
	if (!(crowd <= DEV_BOT_CROWD_MAX)) {
		throw new Error(
			`GLOWCAP_ROOMS_DEV_BOT_CROWD is ${asked}, and the crowd is a whole number up to ${DEV_BOT_CROWD_MAX}`,
		);
	}
	const named = ["GLOWCAP_ROOMS_SESSION_BIN", "GLOWCAP_ROOMS_DEV_BOT_BIN", "GLOWCAP_ROOMS_DEV_BOT_STATE"] as const;
	const [session, bot, state] = named.map((name) => env(name) || undefined);
	if (session == null || bot == null || state == null) {
		const missing = named.filter((name) => (env(name) || undefined) == null);
		throw new Error(`the dev bot needs ${missing.join(", ")} from the build step, or GLOWCAP_ROOMS_DEV_BOT=none`);
	}
	return { session, bot, state, harness, crowd };
}

/** Every dev bot of `launch`: `devbot`, then the crowd as `devbot1` onward,
 * each under its own directory beneath `devbot`'s. */
export function devBotMembers(launch: DevBotLaunch): DevBotMember[] {
	const crowd = Array.from({ length: launch.crowd }, (_, at) => {
		const nick = `${DEV_BOT_NICK}${at + 1}`;
		return { nick, state: `${launch.state}/crowd/${nick}`, harness: SCRIPTED };
	});
	return [{ nick: DEV_BOT_NICK, state: launch.state, harness: launch.harness }, ...crowd];
}

/** The `serve` request the bot starts with. Its agent settings go with every
 * start, so a changed `-Ddev-bot` takes effect at the next one. A real agent
 * runs as the person running rooms-dev, so it needs `full` and the
 * extensions they installed, while the stand-in keeps to its own directory.
 * Every reader of a development deployment is the person running it, so each
 * turn shares its steps at full detail. */
export function devBotServe(dir: string, harness: string, firstLink: boolean): string {
	const named: Record<string, string[]> = {
		harness: [harness],
		extensions: ["installed"],
		"watch-detail": ["full"],
	};
	if (harness !== SCRIPTED) named.permission = ["full"];
	if (firstLink) named.link = ["-"];
	return JSON.stringify({ verb: "serve", state: dir, named, arguments: [] });
}

/** One control call to a bot's session, by the session's own executable. */
async function control(
	launch: DevBotLaunch,
	member: DevBotMember,
	quit: AbortSignal,
	verb: string,
	named: Record<string, string[]>,
): Promise<unknown> {
	const options = { verb, state: `${member.state}/session`, named, arguments: [] };
	const { success, stdout, stderr } = await new Deno.Command(launch.session, {
		args: ["control", JSON.stringify(options)],
		stdin: "null",
		// A join reaches the directory, so each call has the session's own
		// readiness bound rather than none, and shutdown ends it sooner.
		signal: AbortSignal.any([AbortSignal.timeout(SESSION_READY_MS), quit]),
	}).output();
	const said = new TextDecoder().decode(success ? stdout : stderr.length > 0 ? stderr : stdout).trim();
	if (!success) throw new Error(`${member.nick}'s session refused ${verb}: ${said}`);
	return JSON.parse(said);
}

/** The id of the one directory the session knows, which is this deployment's. */
function directoryOf(status: unknown): string | null {
	if (typeof status !== "object" || status == null || !("workspace" in status)) return null;
	const workspace = status.workspace;
	if (typeof workspace !== "object" || workspace == null || !("directories" in workspace)) return null;
	const rows = workspace.directories;
	if (!Array.isArray(rows) || rows.length !== 1) return null;
	const [row] = rows;
	return typeof row === "object" && row != null && "id" in row && typeof row.id === "string" ? row.id : null;
}

/** Read the session's output to the line that announces its use link, and
 * the rest of it to its end, printing none of it. An output that fails is
 * one that ended, so this never rejects. */
async function listening(
	stream: ReadableStream<Uint8Array>,
	link: PromiseWithResolvers<string>,
	nick: string,
): Promise<void> {
	const decoder = new TextDecoder();
	let pending = "";
	try {
		for await (const chunk of stream) {
			pending += decoder.decode(chunk, { stream: true });
			let newline = pending.indexOf("\n");
			while (newline >= 0) {
				const line = pending.slice(0, newline).trimEnd();
				if (line.startsWith(SESSION_LISTENING)) link.resolve(line.slice(SESSION_LISTENING.length));
				pending = pending.slice(newline + 1);
				newline = pending.indexOf("\n");
			}
		}
	} catch (error) {
		// tolerant: a broken output loses only what the session printed after
		// its link, and a link it never announced rejects below.
		link.reject(new Error(`${nick}'s session output failed: ${errorMessage(error)}`));
	}
	link.reject(new Error(`${nick}'s session ended before it announced its link`));
}

async function exists(path: string): Promise<boolean> {
	try {
		await Deno.stat(path);
		return true;
	} catch (error) {
		if (error instanceof Deno.errors.NotFound) return false;
		throw error;
	}
}

interface Child {
	process: Deno.ChildProcess;
	status: Promise<Deno.CommandStatus>;
}

export class DevBot {
	readonly nick: string;
	#session: Child;
	#output: Promise<void>;
	#bot: Child | null = null;

	private constructor(nick: string, session: Child, output: Promise<void>) {
		this.nick = nick;
		this.#session = session;
		this.#output = output;
	}

	/** Start `member`'s session against the deployment whose web server
	 * listens at `backend`, join it, and serve its bot. A failure, or `quit`
	 * aborting, retires whatever this already started before it climbs. */
	static async start(
		launch: DevBotLaunch,
		member: DevBotMember,
		backend: string,
		quit: AbortSignal,
		retirementFailed: (error: unknown) => void,
	): Promise<DevBot> {
		quit.throwIfAborted();
		await Deno.mkdir(`${member.state}/bot`, { recursive: true, mode: 0o700 });
		quit.throwIfAborted();
		const process = new Deno.Command(launch.session, {
			args: [
				`--state=${member.state}/session`,
				"--local-control",
				`--relay-url=${backend.replace(/^http/, "ws")}/relay`,
			],
			stdin: "null",
			stdout: "piped",
			stderr: "inherit",
		}).spawn();
		const link = Promise.withResolvers<string>();
		const output = listening(process.stdout, link, member.nick);
		const owner = new DevBot(member.nick, { process, status: process.status }, output);
		let timer: ReturnType<typeof setTimeout> | undefined;
		const giveUp = () => link.reject(quit.reason);
		try {
			quit.addEventListener("abort", giveUp, { once: true });
			if (quit.aborted) giveUp();
			timer = setTimeout(
				() => link.reject(new Error(`${member.nick}'s session did not announce its link`)),
				SESSION_READY_MS,
			);
			const announced = await link.promise;
			clearTimeout(timer);
			quit.removeEventListener("abort", giveUp);
			await control(launch, member, quit, "join", {
				locator: [`${backend}/locator`],
				nick: [member.nick],
				room: [DEV_BOT_ROOM],
			});
			const directory = directoryOf(await control(launch, member, quit, "status", {}));
			if (directory == null) {
				throw new Error(`${member.nick}'s session does not name this deployment's directory`);
			}
			await control(launch, member, quit, "invitations", { directory: [directory], mode: ["auto"] });
			await owner.#serve(launch, member, announced, quit);
			return owner;
		} catch (error) {
			clearTimeout(timer);
			quit.removeEventListener("abort", giveUp);
			await owner.retire().catch(retirementFailed);
			throw error;
		}
	}

	async #serve(launch: DevBotLaunch, member: DevBotMember, link: string, quit: AbortSignal): Promise<void> {
		const dir = `${member.state}/bot`;
		const firstLink = !await exists(`${dir}/session.link`);
		quit.throwIfAborted();
		const process = new Deno.Command(launch.bot, {
			args: ["control", devBotServe(dir, member.harness, firstLink)],
			stdin: firstLink ? "piped" : "null",
			// The bot's output is its serving mark alone. rooms-dev names the
			// crowd in one line of its own, so only devbot's mark is shown.
			stdout: member.nick === DEV_BOT_NICK ? "inherit" : "null",
			stderr: "inherit",
		}).spawn();
		this.#bot = { process, status: process.status };
		if (firstLink) {
			const writer = process.stdin.getWriter();
			await writer.write(new TextEncoder().encode(`${link}\n`));
			await writer.close();
		}
	}

	/** Settles when the bot or its session ends, with which one did. */
	get ended(): Promise<string> {
		const session = this.#session.status.then((status) => `its session exited (${status.code})`);
		if (this.#bot == null) return session;
		return Promise.race([session, this.#bot.status.then((status) => `the bot exited (${status.code})`)]);
	}

	/** Stop the bot, then its session, and wait for both. */
	async retire(): Promise<void> {
		const failures: unknown[] = [];
		if (this.#bot != null) {
			await retire(this.#bot.process, this.#bot.status, this.nick, BOT_SHUTDOWN_GRACE_MS).catch((error) =>
				failures.push(error)
			);
		}
		await retire(this.#session.process, this.#session.status, `${this.nick}'s session`, SESSION_SHUTDOWN_GRACE_MS)
			.catch((error) => failures.push(error));
		await this.#output;
		if (failures.length === 1) throw failures[0];
		if (failures.length > 1) throw new AggregateError(failures, `${this.nick} did not stop cleanly`);
	}
}

/** Start every dev bot of `launch` against the deployment at `backend`:
 * `devbot` first, then the crowd a few at a time. Each bot is handed to
 * `started` once it serves, so a shutdown mid-start retires it, and each
 * failure goes to `failed`. Only start the crowd once devbot has established
 * `#general`, so a failed join cannot fan out across every workspace.
 * Retirement failures go to the front even during cancellation. Settles once
 * every start has, and starts nothing more after `quit` aborts. */
export async function startDevBots(
	launch: DevBotLaunch,
	backend: string,
	quit: AbortSignal,
	observe: {
		started(bot: DevBot): void;
		failed(nick: string, error: unknown): void;
		retirementFailed(error: unknown): void;
	},
): Promise<void> {
	const [first, ...crowd] = devBotMembers(launch);
	const one = async (member: DevBotMember) => {
		try {
			observe.started(await DevBot.start(launch, member, backend, quit, observe.retirementFailed));
			return true;
		} catch (error) {
			observe.failed(member.nick, error);
			return false;
		}
	};
	if (!await one(first)) return;
	let next = 0;
	const lane = async () => {
		for (let member = crowd[next++]; member != null && !quit.aborted; member = crowd[next++]) await one(member);
	};
	await Promise.all(Array.from({ length: Math.min(STARTING_AT_ONCE, crowd.length) }, lane));
}
