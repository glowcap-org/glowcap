import { INVALID_ARGUMENT } from "@glowcap/abi";
import { GlowcapError } from "../errors.ts";
import type { LoopChannel } from "../session.ts";
import type { DriverLoop } from "../driver_loop.ts";

/** The loop-backed `Channel` a loop-minted `Session` rides: no byte verbs (the
 * driver loop owns the wire), one closed event the serve promise and teardown
 * share, and the `driverLoop` back-reference `Session`'s loop arms dispatch
 * on. */
export class LoopTransport implements LoopChannel {
	readonly driverLoop: DriverLoop;
	readonly #closed = Promise.withResolvers<void>();

	constructor(driverLoop: DriverLoop) {
		this.driverLoop = driverLoop;
		// A session may close after its event is committed but before the
		// application adopts and serves it. Keep the rejection observable later
		// without making that ownership window an unhandled rejection.
		// best-effort: a close failure nobody waits for is dropped; `waitClosed` returns this same promise.
		void this.#closed.promise.catch(() => {});
	}

	/** Never read by the loop arms; resolves the clean EOF at close so a
	 * stray pump read cannot park forever. */
	read(): Promise<Uint8Array | null> {
		return this.#closed.promise.then(() => null);
	}

	write(_data: Uint8Array): Promise<void> {
		return Promise.reject(
			new GlowcapError(INVALID_ARGUMENT, "the driver loop owns this session's wire"),
		);
	}

	close(): void {
		this.finishClosed(null);
	}

	finishClosed(failure: { readonly error: unknown } | null): void {
		// The first settlement stands.
		if (failure === null) this.#closed.resolve();
		else this.#closed.reject(failure.error);
	}

	waitClosed(): Promise<void> {
		return this.#closed.promise;
	}
}
