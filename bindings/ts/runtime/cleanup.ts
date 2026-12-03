/**
 * Preserve the original thrown value while retaining bounded cleanup failures.
 * Use `secondaryFailures` and `secondaryFailureCount` to inspect later failures,
 * or `FirstFailure` to collect failures across a shutdown operation.
 * This module requires no Host or FFI runtime.
 *
 * @module
 */

import { BINDING_SECONDARY_FAILURE_CAP } from "@glowcap/abi";

const SECONDARY_FAILURE_CAP = BINDING_SECONDARY_FAILURE_CAP;
interface SecondaryFailures {
	readonly retained: unknown[];
	total: number;
}
const secondaryByFailure = new WeakMap<object, SecondaryFailures>();

/** Project user-supplied failures into diagnostics even when their getters
 * or string conversions throw. */
export function describeThrown(error: unknown): { primaryName: string; primaryMessage: string } {
	try {
		if (error instanceof Error) {
			const name = error.name;
			return {
				primaryName: typeof name === "string" && name.length > 0 ? name : "Error",
				primaryMessage: String(error.message),
			};
		}
		return { primaryName: "ThrownValue", primaryMessage: String(error) };
	} catch {
		return { primaryName: "ThrownValue", primaryMessage: "Thrown value cannot be formatted" };
	}
}

/** Cleanup and consequence failures retained without replacing the exact
 * object originally thrown. Works for frozen Error subclasses as well as
 * ordinary extensible errors; primitives have no identity-bearing attachment
 * surface and therefore report no secondary list. */
export function secondaryFailures(error: unknown): readonly unknown[] {
	return typeof error === "object" && error !== null ? secondaryByFailure.get(error)?.retained ?? [] : [];
}

/** Total consequences observed, including those beyond the bounded exact list. */
export function secondaryFailureCount(error: unknown): number {
	return typeof error === "object" && error !== null ? secondaryByFailure.get(error)?.total ?? 0 : 0;
}

/** Attach a later failure while returning the exact primary unchanged. */
export function retainSecondaryFailure(primary: unknown, secondary: unknown, observedCount = 1): unknown {
	if (Object.is(primary, secondary)) return primary;
	if (typeof primary !== "object" || primary === null) return primary;
	const state = secondaryByFailure.get(primary) ?? { retained: [], total: 0 };
	state.total = Math.min(Number.MAX_SAFE_INTEGER, state.total + Math.max(1, observedCount));
	if (state.retained.length < SECONDARY_FAILURE_CAP) state.retained.push(secondary);
	secondaryByFailure.set(primary, state);
	if (primary instanceof Error) {
		try {
			primary.cause = state.retained.length === 1
				? state.retained[0]
				: new AggregateError(state.retained, "additional glowcap cleanup failures");
		} catch {
			// The WeakMap remains authoritative for frozen application errors.
		}
	}
	return primary;
}

/** The first failure a barrier observes, boxed so that `null`, `undefined`,
 * and every other falsy reason still counts as a failure. Each later failure
 * is attached to it in observation order. */
export class FirstFailure {
	#first: { readonly error: unknown } | null = null;

	add(error: unknown): void {
		if (this.#first === null) this.#first = { error };
		else retainSecondaryFailure(this.#first.error, error);
	}

	addRejections(outcomes: readonly PromiseSettledResult<unknown>[]): void {
		for (const outcome of outcomes) {
			if (outcome.status === "rejected") this.add(outcome.reason);
		}
	}

	throwIfAny(): void {
		if (this.#first !== null) throw this.#first.error;
	}
}

/** Run rollback barriers in order, attaching every refusal to the unchanged
 * construction failure. Cleanup is cold-path and must never short-circuit the
 * owners that follow it. It returns no reason, so a thrown thenable is never
 * assimilated by the cleanup barrier. The caller rethrows its primary. */
export async function retainCleanupFailures(
	primary: unknown,
	cleanups: readonly (() => void | Promise<void>)[],
): Promise<void> {
	for (const cleanup of cleanups) {
		try {
			await cleanup();
		} catch (error) {
			retainSecondaryFailure(primary, error);
		}
	}
}

/** Join one constructor's release on success or refusal. An operation failure
 * remains primary when release also fails; a release-only failure is returned
 * to the caller. The constructor reference is dropped exactly once. */
export async function withCleanup(
	operation: () => void | Promise<void>,
	cleanup: () => void | Promise<void>,
): Promise<void> {
	try {
		await operation();
	} catch (primary) {
		await retainCleanupFailures(primary, [cleanup]);
		throw primary;
	}
	await cleanup();
}
