// One retry sequence for the selected reciprocal direct route.
import type { LaterScheduler } from "../session/managed/following.ts";
import { PRESENTATION } from "../presentation.ts";

export interface DirectRecoveryRead {
	readonly watches: readonly string[];
	readonly retry: boolean;
}

export type DirectRecoveryPhase = "quiet" | "checking" | "pending" | "retry" | "completed";

export function directRecovery(
	read: () => Promise<DirectRecoveryRead>,
	selected: () => boolean,
	later: LaterScheduler,
	publish: (phase: DirectRecoveryPhase, result?: DirectRecoveryRead) => void,
	report: (error: unknown) => void,
) {
	let phase: "new" | "running" | "done" | "retry" | "stopped" = "new";
	let cancelWait: (() => void) | undefined;
	const active = () => phase === "running" && selected();
	const clearWait = () => {
		cancelWait?.();
		cancelWait = undefined;
	};

	const recover = async (attempt: number, requested = false) => {
		if (!active()) return;
		try {
			const result = await read();
			clearWait();
			if (!active()) return;
			if (result.retry && attempt < 3) {
				publish("pending", result);
				cancelWait = later(() => void recover(attempt + 1, requested), 300 * (attempt + 1));
				return;
			}
			phase = result.retry ? "retry" : "done";
			publish(result.retry ? "retry" : requested ? "completed" : "quiet", result);
		} catch (error) {
			clearWait();
			if (!active()) return;
			phase = "retry";
			publish("retry");
			report(error);
		}
	};

	return {
		start() {
			if (phase !== "new" || !selected()) return;
			phase = "running";
			cancelWait = later(() => {
				if (active()) publish("checking");
			}, PRESENTATION.connection);
			void recover(0);
		},
		retry() {
			if (phase !== "retry" || !selected()) return;
			phase = "running";
			publish("pending");
			void recover(0, true);
		},
		stop() {
			phase = "stopped";
			clearWait();
		},
	};
}
