/**
 * Turn a thrown value into text without trusting it. A value a behavior or a
 * callback throws can have a getter or a string conversion that throws again,
 * and a second throw on a failure path skips the report the path owed.
 * This module imports nothing, so the archive resolver can use it.
 *
 * @module
 */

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

/** The message of a thrown value, for a caller that reports it as text. */
export function thrownMessage(error: unknown): string {
	return describeThrown(error).primaryMessage;
}

/** `String(error)` for a thrown value whose conversion can itself throw. */
export function thrownText(error: unknown): string {
	try {
		return String(error);
	} catch {
		return "Thrown value cannot be formatted";
	}
}
