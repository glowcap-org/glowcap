// A real bot attached to a real Rooms session, for the proofs that drive one
// through the page. Only the agent adapter is scripted.
import { readAnnounced } from "./announce.ts";
import { spawnOwned } from "./children.ts";
import { ROOT, SESSION } from "./paths.ts";

const devBot = Deno.env.get("GLOWCAP_ROOMS_DEV_BOT_BIN") || ROOT + "zig-out/libexec/rooms-dev-bot";

/** Ask the session whose state is at `session` for one control verb. */
export async function control(session: string, verb: string, named: Record<string, string[]>) {
	const request = { verb, state: session, named, arguments: [] };
	const output = await new Deno.Command(SESSION, {
		args: ["control", JSON.stringify(request)],
		cwd: ROOT,
		stdout: "piped",
		stderr: "piped",
	}).output();
	const decoder = new TextDecoder();
	if (!output.success) throw new Error("session refused " + verb + ": " + decoder.decode(output.stderr));
	return JSON.parse(decoder.decode(output.stdout));
}

/** Serve the bot whose directory is `state + "/bot"` through the access link
 * at `linkPath`, and answer once it serves. */
export async function startBot(state: string, linkPath: string) {
	const bot = spawnOwned(devBot, {
		args: [
			"control",
			JSON.stringify({
				verb: "serve",
				state: state + "/bot",
				named: { link: [linkPath], harness: ["fake-acp"], permission: ["full"], extensions: ["installed"] },
				arguments: [],
			}),
		],
		cwd: ROOT,
		stdout: "piped",
		stderr: "inherit",
	});
	await readAnnounced(bot, { token: "ROOMS-BOT-SERVING", who: "agent bot" });
	return bot;
}
