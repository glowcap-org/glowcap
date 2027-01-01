import { type Argument, Ref, type Session } from "@glowcap/runtime";
import { hasCapability, refuseCapabilityArguments, releaseCapabilityArguments } from "./argument_custody.ts";
import { settleCapabilityCleanup } from "./capability_cleanup.ts";
import { claimWithin } from "./deadline.ts";
import { REQUEST_TIMEOUT_MS } from "../generated/application_data.ts";

export type RequestSession = Pick<Session, "send" | "release">;

/** A data reply cannot transfer authority. File reads and writes have a
 * longer stall budget than ordinary calls. */
export async function ask(
	session: RequestSession,
	target: Ref,
	verb: string,
	args: Argument[],
	what: string,
	ms: number = REQUEST_TIMEOUT_MS,
): Promise<Argument> {
	const value = await askWithCapabilities(session, target, verb, args, what, ms);
	if (hasCapability(value)) {
		refuseCapabilityArguments(session, [value], `${verb} answered with unexpected authority`);
	}
	return value;
}

/** The caller owns every occurrence in an on-time reply and must return
 * anything it cannot adopt. A late lease may require revocation before release. */
export function askWithCapabilities(
	session: RequestSession,
	target: Ref,
	verb: string,
	args: Argument[],
	what: string,
	ms: number = REQUEST_TIMEOUT_MS,
	retireLate?: (ref: Ref) => void,
): Promise<Argument> {
	return claimWithin(session.send(target, verb, args), what, ms, (late) => {
		if (retireLate && late instanceof Ref) return retireLate(late);
		settleCapabilityCleanup(`${what}: late capability release failed`, () => {
			const failure = releaseCapabilityArguments(session, [late]);
			if (failure != null) throw failure;
		});
	});
}

/** The caller takes exactly one capability. */
export async function askRef(
	session: RequestSession,
	target: Ref,
	verb: string,
	args: Argument[],
	what: string,
	wrong: string,
	retireLate?: (ref: Ref) => void,
): Promise<Ref> {
	const answer = await askWithCapabilities(session, target, verb, args, what, REQUEST_TIMEOUT_MS, retireLate);
	if (answer instanceof Ref) return answer;
	return refuseCapabilityArguments(session, [answer], wrong);
}
