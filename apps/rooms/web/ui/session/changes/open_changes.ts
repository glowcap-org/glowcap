// The changes this session has not finished, whoever holds them. The receipt
// inventory the workspace keeps owns which receipts are still open, the
// session adds the results it still has to save and the work without a
// receipt, and a committed receipt nothing here still has to save is done.
// The Session tab offers the list while it has rows, and the recovery card
// draws its rows from it, so both read this one derivation.

import { useEffect, useState, useSyncExternalStore } from "react";
import { noSubscription } from "../../state/subscription.ts";
import type { RoomsSession } from "../session.ts";
import type { EffectView } from "../model.ts";
import type { SessionEffects } from "./effects.ts";
import { recoveryEnded, recoveryStatus } from "../../../../lib/text/recovery.ts";
import { refusalText } from "../../../../lib/text/failure.ts";

type OpenChangeState = keyof typeof recoveryStatus;
function isOpenChangeState(status: string): status is OpenChangeState {
	return Object.hasOwn(recoveryStatus, status);
}

export type OpenChange = {
	readonly id: string;
	readonly status: string;
	readonly state: OpenChangeState;
	/** The one act that moves the change on, or null while it is still running. */
	readonly act: "complete" | "acquire" | null;
	/** Whether the reader may let the change go without an outcome. */
	readonly letGo: boolean;
	readonly resumable?: boolean;
};

/** The open changes, from the session's own state and the inventory `rows`,
 * which are null until the first read has landed. */
export function openChanges(session: RoomsSession, rows: readonly EffectView[] | null): OpenChange[] {
	const holding = new Set(session.pending);
	const acquiring = new Set(
		[...session.pendingOperations].filter((operation) => operation.acquiring).map((operation) => operation.id),
	);
	const recoverable = new Set([...session.recoverable, ...session.requests.recoverable]);
	const receipted = new Set((rows ?? []).map((row) => row.operation));
	const known = (status: string): OpenChangeState => isOpenChangeState(status) ? status : "unknown";
	// What each held acquisition's lifecycle knows of its outcome.
	const outcomes = new Map(session.requests.diagnostics.map((row) => [row.operation, row.outcome]));
	return [
		...session.requests.pending.map((id): OpenChange => {
			const committed = outcomes.get(id) === "committed";
			const ready = recoverable.has(id);
			return {
				id,
				status: committed ? "committed" : "unknown",
				state: ready ? (committed ? "saving" : "unknown") : "working",
				act: ready ? "acquire" : null,
				// Every row has an exit. The session's own state says what it
				// holds, so letting go drops only this page's part: a request
				// nothing settled, or the showing of one that went through.
				letGo: ready,
			};
		}),
		...(rows ?? []).filter((row) => !row.released && (row.status !== "committed" || holding.has(row.operation)))
			.map(
				(row): OpenChange => {
					const id = row.operation;
					const ready = holding.has(id) ? recoverable.has(id) : row.resumable;
					// Held work that is not recoverable is still running here.
					const running = holding.has(id) && !ready;
					return {
						id,
						status: row.status,
						resumable: row.resumable,
						state: running ? "working" : known(row.status),
						act: ready ? "complete" : null,
						// Paused executors still own admitted work and its settlement.
						letGo: !running && !row.resumable && !acquiring.has(id) && row.status !== "pending",
					};
				},
			),
		// Held here with no receipt: still being admitted, or its receipt has
		// left the window, which leaves its outcome unknown for good.
		...session.pending.filter((id) => !receipted.has(id)).map((id): OpenChange => ({
			id,
			status: "held",
			state: recoverable.has(id) ? "unknown" : "working",
			act: recoverable.has(id) ? "complete" : null,
			letGo: recoverable.has(id) && !acquiring.has(id),
		})),
	];
}

/** What the card says of a change one of its acts ended. */
export type EndedSaid = { readonly words: string; readonly committed: boolean };

/** Hear the verdicts on changes the card's acts run on. `run` names the change
 * when its act starts. A verdict heard while the act runs ends the row, and
 * `said` hears the change's name with what became of it, so the act's own
 * refusal of that verdict is not said again. A change that ends while no act
 * runs on it says nothing here. */
export function actVerdicts(
	effects: Pick<SessionEffects, "onEnded">,
	said: (id: string, ended: EndedSaid) => void,
): { run(id: string, label: string, act: () => Promise<void>): Promise<void>; stop(): void } {
	const acting = new Map<string, string>();
	const stop = effects.onEnded((id, verdict, refusal) => {
		const label = acting.get(id);
		if (label == null) return;
		acting.delete(id);
		said(id, {
			words: recoveryEnded(label, refusalText(refusal)),
			committed: verdict === "result-expired",
		});
	});
	return {
		async run(id, label, act) {
			acting.set(id, label);
			try {
				await act();
			} catch (error) {
				if (acting.has(id)) throw error;
			} finally {
				acting.delete(id);
			}
		},
		stop,
	};
}

/** The open changes, re-read from the workspace whenever the session changes
 * while `active`. `rows` is null until the first read since activation lands,
 * and `failure` is the words of a read that did not land, or empty. `away` says
 * the read failed only because the link is being replaced. The
 * caller repaints when the session's own admission and retry state changes,
 * not only when a read lands. */
export function useOpenChanges(
	session: RoomsSession,
	active: boolean,
): {
	readonly rows: EffectView[] | null;
	readonly changes: OpenChange[];
	readonly failure: string;
	readonly away: boolean;
} {
	const [rows, setRows] = useState<EffectView[] | null>(null);
	const [failure, setFailure] = useState("");
	// The read ended because the link is away, so the rows stay and read again
	// once a link replaces it.
	const [away, setAway] = useState(false);
	// The recovery card stays mounted for acts that outlive it. While
	// closed it need not serialize every admission and retry snapshot.
	const snapshot = () =>
		!active ? "" : JSON.stringify([
			session.pending,
			session.recoverable,
			session.requests.pending,
			session.requests.recoverable,
			session.updatesRetrying,
			session.updatesFailure != null,
		]);
	const subscribe = active ? session.subscribe : noSubscription;
	useSyncExternalStore(subscribe, snapshot, () => "");
	useEffect(() => {
		if (!active) {
			setRows(null);
			setFailure("");
			setAway(false);
			return;
		}
		let current = true;
		let dirty = false;
		let reading = false;
		// One read at a time: a change during a read marks it dirty, and the
		// read runs again once, so the rows shown are never older than the last
		// change.
		const refresh = () => {
			dirty = true;
			if (reading) return;
			reading = true;
			void (async () => {
				try {
					while (current && dirty) {
						dirty = false;
						try {
							const read: EffectView[] = await session.request((workspace) => workspace.effects());
							if (current && !dirty) {
								setRows(read);
								setFailure("");
								setAway(false);
							}
						} catch (error) {
							if (current && !dirty) {
								setAway(session.linkEnded(error));
								setFailure(refusalText(error));
							}
						}
					}
				} finally {
					reading = false;
				}
			})();
		};
		const unsubscribe = session.subscribe(refresh);
		refresh();
		return () => {
			current = false;
			unsubscribe();
		};
	}, [active, session]);
	return { rows, changes: active ? openChanges(session, rows) : [], failure, away };
}
