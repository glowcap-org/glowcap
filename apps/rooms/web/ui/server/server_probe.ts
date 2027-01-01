// Live locator reads and browser permission guidance for the selected Rooms server.
import * as z from "zod/mini";
import { refusalText } from "../../../lib/text/failure.ts";
import { applicationModule, applicationProjection } from "../rust/application.ts";
import { addressSpace, localNetworkBlock, type LocalNetworkRefusal } from "./local_network.ts";

const ServerLocatorReplySchema = z.discriminatedUnion("kind", [
	z.object({ kind: z.literal("answers"), directory: z.string() }),
	z.object({ kind: z.literal("elsewhere") }),
	z.object({ kind: z.literal("refused"), status: z.number() }),
	z.object({ kind: z.literal("redirected") }),
	z.object({ kind: z.literal("hidden") }),
	z.object({ kind: z.literal("unreachable") }),
	z.object({ kind: z.literal("timedOut") }),
]);
export type ServerLocatorReply = z.infer<typeof ServerLocatorReplySchema>;
export async function locateRoomsServer(base: string): Promise<ServerLocatorReply> {
	const reply = await applicationModule().locateRoomsServer(base);
	return applicationProjection(reply, ServerLocatorReplySchema, "locator reply");
}

/** What a server at `base` says to this page before anything is saved, or why
 * this browser let nothing through. `blocked` stands between a page from the
 * public internet and a server on the person's own computer or network until
 * they allow it. `insecure` is an `http:` address on a page served over
 * `https:`, which a browser refuses unless the server is on this computer, or
 * on the person's own network once they allow that. */
export type ServerProbe =
	| ServerLocatorReply
	| { readonly kind: "blocked"; readonly permission: LocalNetworkRefusal }
	| { readonly kind: "insecure" };
/** Every answer but the one that names a directory. */
export type ServerTrouble = Exclude<ServerProbe, { kind: "answers" }>;

/** Report the application’s locator result, with browser permission advice
 * when a failed read crossed into the local network. */
export async function probeServer(
	base: string,
	read = locateRoomsServer,
	blocked = localNetworkBlock,
	page = globalThis.location?.protocol,
): Promise<ServerProbe> {
	const reply = await read(base);
	if (reply.kind !== "unreachable" && reply.kind !== "timedOut") return reply;
	const target = new URL(base);
	const permission = await blocked(target);
	if (permission === "prompt" || permission === "denied") return { kind: "blocked", permission };
	const space = addressSpace(target.hostname);
	const barred = space === "public" || (space === "local" && permission !== "granted");
	return page === "https:" && target.protocol === "http:" && barred ? { kind: "insecure" } : reply;
}

/** What a probe leads to: what the server said, or the refusal text of a probe
 * that failed outright, so a caller that waits on it is never left waiting. */
export type ProbeOutcome =
	| { readonly kind: "said"; readonly said: ServerProbe }
	| { readonly kind: "refused"; readonly why: string };

/** Why a finished read named no directory, or null when the server answered. A
 * server that answers and hosts no directory is `elsewhere`, a plain fact. */
export function readTrouble(
	read: ProbeOutcome | undefined,
): Exclude<ProbeOutcome, { said: ServerProbe }> | ServerTrouble | null {
	if (read == null) return null;
	if (read.kind === "refused") return read;
	return read.said.kind === "answers" || read.said.kind === "elsewhere" ? null : read.said;
}

/** A finished test and the address it tested. */
export interface Tested {
	readonly base: string;
	readonly outcome: ProbeOutcome;
}

/** What the Server field shows of its last test. A result belongs to the
 * address it tested, so nothing shows once the field has moved on, and the
 * latest test is the only one held, so a failure withdraws an earlier pass. */
export function testShown(
	tested: Tested | null,
	base: string | null,
): { readonly said: ServerProbe | null; readonly why: string } {
	if (tested == null || tested.base !== base) return { said: null, why: "" };
	return tested.outcome.kind === "said"
		? { said: tested.outcome.said, why: "" }
		: { said: null, why: tested.outcome.why };
}

/** Run `probe` on `base`, answering a rejection as its refusal text. */
export async function probeOutcome(base: string, probe = probeServer): Promise<ProbeOutcome> {
	try {
		return { kind: "said", said: await probe(base) };
	} catch (error) {
		return { kind: "refused", why: refusalText(error) };
	}
}
