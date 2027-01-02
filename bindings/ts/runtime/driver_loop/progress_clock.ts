/** Allocation-neutral JavaScript projection of the driver's complete
 * pending-work deadline. FFI code owns policy; the loop owns the timer slot
 * and these mechanics turn its nearest duration into one scheduler wake. */

import { loopS } from "../internal/ffi/driver.ts";
import type { Ptr } from "../internal/ffi/runtime.ts";
import { checkDriver } from "../internal/driver_failure.ts";

import type { Timer } from "../timer.ts";

export type DriverProgressTimer = Timer | null;

/** Milliseconds to the nearest close/session/dial/listener deadline, clamped
 * at zero, or -1 while readiness alone can advance terminal progress. */
export class DriverDeadline {
	// The synchronous query borrows this loop's slot only until it returns.
	readonly #ms = new Int32Array(1);
	readonly #bytes = new Uint8Array(this.#ms.buffer);

	read(handle: Ptr): number {
		checkDriver(loopS.glowcap_driver_step_wait_ms(handle, this.#bytes));
		return this.#ms[0]!;
	}
}

export function clearProgressClock(timer: DriverProgressTimer): null {
	if (timer != null) clearTimeout(timer);
	return null;
}

export function armProgressClock(
	waitMs: number,
	wake: () => void,
): DriverProgressTimer {
	return waitMs < 0 ? null : setTimeout(wake, waitMs);
}

/** Park until loop activity or the nearest FFI deadline. The expiry
 * becomes authoritative only when the caller performs its next step. */
export async function waitForProgressClock(
	activity: Promise<void>,
	waitMs: number,
): Promise<void> {
	if (waitMs < 0) {
		await activity;
		return;
	}
	let timer: ReturnType<typeof setTimeout> | undefined;
	const deadline = new Promise<void>((resolve) => {
		timer = setTimeout(resolve, waitMs);
	});
	try {
		await Promise.race([activity, deadline]);
	} finally {
		clearTimeout(timer);
	}
}
