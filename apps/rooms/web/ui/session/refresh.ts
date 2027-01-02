/** One read at a time. A change during the read invalidates its result
 * and schedules one more read. Disposing the owner also drops late failures. */
export function refreshing<T>(read: () => Promise<T>, publish: (value: T) => void, refuse: (error: unknown) => void) {
	let active = true;
	let reading = false;
	let dirty = false;
	async function drain() {
		reading = true;
		try {
			while (active && dirty) {
				dirty = false;
				try {
					const value = await read();
					if (active && !dirty) publish(value);
				} catch (error) {
					if (active && !dirty) refuse(error);
				}
			}
		} finally {
			reading = false;
		}
	}
	return {
		refresh() {
			if (!active) return;
			dirty = true;
			if (!reading) void drain();
		},
		close() {
			active = false;
		},
	};
}
