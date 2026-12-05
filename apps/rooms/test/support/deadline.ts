// A scenario's whole-run deadline, which says where the run stood when it
// fired.
//
// A scenario's own waits each carry a bound and a message, and their bounds
// add up to more than the run is allowed. So a run can stall across several
// waits and meet this deadline before any of them reports. The scenario names
// each part as it starts, and the deadline's failure carries the last name.

import { fail } from "./fail.ts";

/** The environment variable through which the build step names its wrapper. */
const WRAPPER_SECONDS_ENV = "GLOWCAP_PROOF_WRAPPER_SECONDS";
/** Time the scenario keeps after its deadline to report and clean up. */
const WRAPPER_MARGIN_SECONDS = 30;

/** The scenario's seconds: the wrapper's, less the margin the wrapper leaves. */
export function scenarioSeconds(wrapper: string | undefined): number {
	if (wrapper === undefined || wrapper === "") {
		throw new Error(
			`${WRAPPER_SECONDS_ENV} is not set: run this proof through its \`zig build rooms-web-*\` step, which owns its deadline`,
		);
	}
	const seconds = Number(wrapper);
	if (!Number.isInteger(seconds) || seconds <= WRAPPER_MARGIN_SECONDS) {
		throw new Error(
			`${WRAPPER_SECONDS_ENV} must be a whole number above ${WRAPPER_MARGIN_SECONDS}, not ${wrapper}`,
		);
	}
	return seconds - WRAPPER_MARGIN_SECONDS;
}

interface Deadline {
	/** Names the part of the scenario that starts here. */
	at(part: string): void;
	clear(): void;
}

/** Bounded by the build step's wrapper deadline, which owns the total. */
export function scenarioDeadline(name: string): Deadline {
	const seconds = scenarioSeconds(Deno.env.get(WRAPPER_SECONDS_ENV));
	let part = "starting";
	const timer = setTimeout(
		() => fail(`${name} scenario timed out after ${seconds}s while ${part}`),
		seconds * 1000,
	);
	return {
		at: (next) => {
			part = next;
		},
		clear: () => clearTimeout(timer),
	};
}
