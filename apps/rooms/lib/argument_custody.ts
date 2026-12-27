// Capability-occurrence cleanup for application protocol arguments.

import { type Argument, PSet, PStruct, Ref, retainSecondaryFailure, type Session, Tagged } from "@glowcap/runtime";

export type CapabilityReleaser = Pick<Session, "release">;

const NO_CAPABILITIES: ReadonlySet<Ref> = new Set();

// Stop at the first match. Cleanup visits every occurrence, including
// repeated references to the same object.
function visitCapabilities(value: Argument, visit: (capability: Ref) => boolean): boolean {
	if (value == null || typeof value !== "object") return false;
	if (value instanceof Ref) return visit(value);
	if (value instanceof PStruct) {
		for (const [, entry] of value.entries) {
			if (visitCapabilities(entry, visit)) return true;
		}
		return false;
	}
	let entries: readonly Argument[];
	if (Array.isArray(value)) entries = value;
	else if (value instanceof PSet) entries = value.items;
	else if (value instanceof Tagged) entries = value.value;
	else return false;

	for (const entry of entries) {
		if (visitCapabilities(entry, visit)) return true;
	}
	return false;
}

const found = () => true;

export function hasCapability(value: Argument): boolean {
	return visitCapabilities(value, found);
}

export function hasCapabilityArguments(args: readonly Argument[]): boolean {
	return args.some(hasCapability);
}

/** Release every capability occurrence not explicitly adopted, preserving the
 * primary failure and every cleanup failure in their observed order. */
export function releaseCapabilityArguments(
	session: CapabilityReleaser,
	args: readonly Argument[],
	keep: ReadonlySet<Ref> = NO_CAPABILITIES,
	primary: unknown | null = null,
): unknown | null {
	let failure = primary;
	const release = (capability: Ref): boolean => {
		if (keep.has(capability)) return false;
		try {
			session.release(capability);
		} catch (cleanup) {
			failure = failure == null ? cleanup : retainSecondaryFailure(failure, cleanup);
		}
		return false;
	};
	for (const argument of args) visitCapabilities(argument, release);
	return failure;
}

export function refuseCapabilityArguments(
	session: CapabilityReleaser,
	args: readonly Argument[],
	message: string,
): never {
	throw releaseCapabilityArguments(session, args, NO_CAPABILITIES, new Error(message));
}

export function throwAfterReleasingCapabilities(
	session: CapabilityReleaser,
	args: readonly Argument[],
	failure: unknown,
): never {
	throw releaseCapabilityArguments(session, args, NO_CAPABILITIES, failure);
}

/** Release surplus occurrences while retaining the parsed capability set. A
 * cleanup refusal makes the call itself unsafe to accept, so the retained set
 * is returned too and the combined failure is surfaced. */
export function releaseUnexpectedCapabilityArguments(
	session: CapabilityReleaser,
	args: readonly Argument[],
	keep: ReadonlySet<Ref>,
	cleanupMessage: string,
): void {
	const failure = releaseCapabilityArguments(session, args, keep);
	if (failure == null) return;
	throw releaseCapabilityArguments(
		session,
		[...keep],
		NO_CAPABILITIES,
		new Error(cleanupMessage, { cause: failure }),
	);
}

export function releaseUnclaimedCapabilityArguments(
	session: CapabilityReleaser,
	args: readonly Argument[],
	cleanupMessage: string,
): void {
	releaseUnexpectedCapabilityArguments(session, args, NO_CAPABILITIES, cleanupMessage);
}
