// Live locator reads and browser permission guidance for the selected Rooms server.
import * as z from "zod/mini";
import { refusalText } from "../../lib/text/failure.ts";
import { applicationModule, applicationProjection } from "./application.ts";
import { localNetworkBlock, type LocalNetworkRefusal } from "./local_network.ts";

const ServerLocatorReplySchema = z.discriminatedUnion("kind", [
	z.object({ kind: z.literal("answers"), directory: z.string() }),
	z.object({ kind: z.literal("elsewhere") }),
	z.object({ kind: z.literal("unavailable") }),
	z.object({ kind: z.literal("timedOut") }),
]);
export type ServerLocatorReply = z.infer<typeof ServerLocatorReplySchema>;
export async function locateRoomsServer(base: string): Promise<ServerLocatorReply> {
	const reply = await applicationModule().locateRoomsServer(base);
	return applicationProjection(reply, ServerLocatorReplySchema, "locator reply");
}

/** What a server at `base` says to this page before anything is saved, or
 * `blocked`: this browser stands between a page from the public internet and
 * a server on the person's own computer or network until they allow it. */
export type ServerProbe = ServerLocatorReply | { readonly kind: "blocked"; readonly permission: LocalNetworkRefusal };

/** Report the application’s locator result, with browser permission advice
 * when a failed read crossed into the local network. */
export async function probeServer(
	base: string,
	read = locateRoomsServer,
	blocked = localNetworkBlock,
): Promise<ServerProbe> {
	const reply = await read(base);
	if (reply.kind !== "unavailable" && reply.kind !== "timedOut") return reply;
	const permission = await blocked(new URL(base));
	return permission === "prompt" || permission === "denied" ? { kind: "blocked", permission } : reply;
}

/** What a probe leads to: what the server said, or the refusal text of a probe
 * that failed outright, so a caller that waits on it is never left waiting. */
export type ProbeOutcome =
	| { readonly kind: "said"; readonly said: ServerProbe }
	| { readonly kind: "refused"; readonly why: string };

/** What the Server field holds after a test: the latest test only. A server
 * that said something keeps it and drops any earlier refusal, and a probe that
 * failed outright drops any earlier answer, so Save never follows a pass the
 * latest test withdrew. */
export function testSettled(base: string, outcome: ProbeOutcome): TestSettled {
	return outcome.kind === "said"
		? { probe: { base, said: outcome.said }, why: "" }
		: { probe: null, why: outcome.why };
}
export interface TestSettled {
	readonly probe: { readonly base: string; readonly said: ServerProbe } | null;
	readonly why: string;
}

/** Run `probe` on `base`, answering a rejection as its refusal text. */
export async function probeOutcome(base: string, probe = probeServer): Promise<ProbeOutcome> {
	try {
		return { kind: "said", said: await probe(base) };
	} catch (error) {
		return { kind: "refused", why: refusalText(error) };
	}
}
