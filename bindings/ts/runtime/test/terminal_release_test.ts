import { INTERNAL, INVALID_ARGUMENT, IO, OK, releaseResultCode, releaseResultConsumed } from "@glowcap/abi";
import { GlowcapError, secondaryFailures } from "../errors.ts";
import type { DriverReleaseOutcome } from "../internal/driver_failure.ts";
import { TerminalDriverRelease } from "../driver_loop/terminal_release.ts";
import { deferFinalizerRetry, drainFinalizerRetries, pendingFinalizerRetryCount } from "../finalizer_retry.ts";
import { assert, assertEquals } from "../../test/assert.ts";

function outcome(code: number, error: GlowcapError | null): DriverReleaseOutcome {
	return { code: releaseResultCode(code), consumed: releaseResultConsumed(code), failure: null, error };
}

Deno.test("an observed close refusal waits for the next safe boundary", () => {
	const primary = new GlowcapError(INTERNAL, "driver loop failed");
	const refusal = new GlowcapError(INVALID_ARGUMENT, "release refused");
	let attempts = 0;
	let commits = 0;
	const retries: Array<() => void> = [];
	new TerminalDriverRelease(
		primary,
		() => {
			attempts++;
			return outcome(OK, null);
		},
		() => {
			commits++;
		},
		outcome(INVALID_ARGUMENT, refusal),
		(next) => retries.push(next),
	);
	assertEquals(attempts, 0);
	assertEquals(commits, 0);
	assertEquals(secondaryFailures(primary)[0], refusal);
	const retry = retries.shift();
	assert(retry, "the refused release lost its retry owner");
	retry();
	assertEquals(attempts, 1);
	assertEquals(commits, 1);
	retry();
	assertEquals(attempts, 1);
	assertEquals(commits, 1);
	assertEquals(retries.length, 0);
});

Deno.test("terminal release preserves primary and later cleanup consequences", async () => {
	const primary = new GlowcapError(INTERNAL, "step failed");
	const refusal = new GlowcapError(INVALID_ARGUMENT, "release refused");
	const consumedFailure = new GlowcapError(IO, "release teardown failed");
	const cleanup = new Error("wrapper cleanup failed");
	let attempts = 0;
	const retries: Array<() => void> = [];
	const owner = new TerminalDriverRelease(
		primary,
		() => {
			attempts++;
			return attempts === 1 ? outcome(INVALID_ARGUMENT, refusal) : outcome(-IO, consumedFailure);
		},
		() => Promise.reject(cleanup),
		undefined,
		(next) => retries.push(next),
	);
	assert(owner.failure === primary, "terminal release replaced the primary identity");
	assertEquals(attempts, 1);
	assertEquals(owner.retirement, undefined);
	const retry = retries.shift();
	assert(retry, "first refusal was not parked");
	retry();
	assert(owner.retirement, "consumed release did not start retirement");
	await owner.retirement;
	const secondary = secondaryFailures(primary);
	assert(secondary[0] === refusal, "the first refusal moved");
	assert(secondary[1] === consumedFailure, "the consuming release failure disappeared");
	assert(secondary[2] === cleanup, "wrapper cleanup did not remain a consequence");
});

Deno.test("a throwing retry cannot discard later owners or replay a committed prefix", () => {
	const failure = new Error("post-release callback failed");
	let completed = 0;
	let later = 0;
	deferFinalizerRetry(() => completed++);
	deferFinalizerRetry(() => {
		completed++;
		throw failure;
	});
	deferFinalizerRetry(() => later++);
	let observed: unknown;
	try {
		drainFinalizerRetries();
	} catch (error) {
		observed = error;
	}
	assertEquals(observed, failure);
	assertEquals(completed, 2);
	assertEquals(later, 0);
	drainFinalizerRetries();
	assertEquals(completed, 2);
	assertEquals(later, 1);
	assertEquals(pendingFinalizerRetryCount(), 0);
});
