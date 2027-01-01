/** A session's operator inventory reads and sweeps share one admission owner. */
export function createOperatorActivity(afterSweep?: () => void) {
	let reads = 0;
	let status: Readonly<{ sweeping: boolean; reading: boolean }> = { sweeping: false, reading: false };
	const listeners = new Set<() => void>();
	const publish = (sweeping: boolean, reading: boolean) => {
		status = { sweeping, reading };
		for (const listener of listeners) listener();
	};
	return {
		snapshot: () => status,
		subscribe(listener: () => void) {
			listeners.add(listener);
			return () => {
				listeners.delete(listener);
			};
		},
		async readInventory<T>(read: () => Promise<T>): Promise<T | undefined> {
			if (status.sweeping) return;
			if (reads++ === 0) publish(false, true);
			try {
				return await read();
			} finally {
				if (--reads === 0) publish(false, false);
			}
		},
		beginSweep(): boolean {
			if (status.sweeping || reads !== 0) return false;
			publish(true, false);
			return true;
		},
		endSweep(): void {
			publish(false, false);
			afterSweep?.();
		},
	};
}

export type OperatorActivity = ReturnType<typeof createOperatorActivity>;
