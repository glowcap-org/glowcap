// The changes this session has not finished, whoever holds them. The receipt
// inventory the workspace keeps owns which receipts are still open, the
// session adds the results it still has to save and the work without a
// receipt, and a committed receipt nothing here still has to save is done.
// The Session tab offers the list while it has rows, and the recovery card
// draws its rows from it, so both read this one derivation.

import { useEffect, useState, useSyncExternalStore } from "react";
import type { ManagedRoomsSession } from "./session.ts";
import type { EffectView } from "./model.ts";
import type { ManagedEffects } from "./effects.ts";
import { endedRefusal, type ReceiptVerdict } from "./effects_link.ts";
import type { SentWords } from "../../store/ended_changes.ts";
import { recoveryEnded, recoveryStatus } from "../../../../lib/text/recovery_names.ts";
import { refusalText } from "../../../../lib/text/failure.ts";

type OpenChangeState = keyof typeof recoveryStatus;
function isOpenChangeState(status: string): status is OpenChangeState {
	return Object.hasOwn(recoveryStatus, status);
}

type OpenChange = {
	readonly id: string;
	readonly status: string;
	readonly state: OpenChangeState;
	/** The one act that moves the change on, or null while it is still running. */
	readonly act: "complete" | "acquire" | null;
	/** Whether the reader may let the change go without an outcome. */
	readonly letGo: boolean;
	/** How letting it go would end it, by the verdict the release reaches. */
	readonly ending: ReceiptVerdict;
	readonly resumable?: boolean;
};

/** The open changes, from the session's own state and the inventory `rows`,
 * which are null until the first read has landed. */
export function openChanges(session: ManagedRoomsSession, rows: readonly EffectView[] | null): OpenChange[] {
	const holding = new Set(session.pending);
	const acquiring = new Set(
		[...session.pendingOperations].filter((operation) => operation.acquiring).map((operation) => operation.id),
	);
	const recoverable = new Set([...session.recoverable, ...session.actions.recoverable]);
	const receipted = new Set((rows ?? []).map((row) => row.operation));
	const known = (status: string): OpenChangeState => isOpenChangeState(status) ? status : "unknown";
	// What each held acquisition's lifecycle knows of its outcome.
	const outcomes = new Map(session.actions.diagnostics.map((row) => [row.operation, row.outcome]));
	return [
		...session.actions.pending.map((id): OpenChange => {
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
				ending: session.actions.ending(id),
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
						ending: session.effects.ending(id, row.status),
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
			ending: session.effects.ending(id, null),
		})),
	];
}

/** What the card says of a change that ended while it was open. */
export type EndedSaid = { readonly words: string; readonly committed: boolean };

/** Hear the verdicts on the changes the card shows. `show` names the rows the
 * card shows, and `run` names the change its act starts on. A verdict on
 * either ends the row, and `said` hears the change's name with what became
 * of it, so the act's own refusal of that verdict is not said again. A send
 * that never went out is named by its own words, with the `name` the last
 * `show` gave, so a row the page holds no request for is named too. A change
 * the card never showed says nothing here. */
export function actVerdicts(
	effects: Pick<ManagedEffects, "onEnded">,
	said: (id: string, ended: EndedSaid) => void,
): {
	show(rows: Iterable<readonly [id: string, label: string]>, name: (words: SentWords) => string): void;
	run(id: string, label: string, act: () => Promise<void>): Promise<void>;
	stop(): void;
} {
	let shown = new Map<string, string>();
	let named: ((words: SentWords) => string) | null = null;
	const acting = new Map<string, string>();
	const stop = effects.onEnded((id, ended) => {
		const { verdict } = ended;
		const label = acting.get(id) ?? shown.get(id);
		if (label == null) return;
		acting.delete(id);
		shown.delete(id);
		const words = ended.verdict === "not-sent" ? ended.words : undefined;
		said(id, {
			words: recoveryEnded(
				words == null || named == null ? label : named(words),
				refusalText(endedRefusal(ended)),
			),
			committed: verdict === "result-expired",
		});
	});
	return {
		show(rows, name) {
			shown = new Map(rows);
			named = name;
		},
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
	session: ManagedRoomsSession,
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
	useSyncExternalStore(session.subscribe, () =>
		JSON.stringify([
			session.pending,
			session.recoverable,
			session.actions.pending,
			session.actions.recoverable,
			session.updatesRetrying,
			session.updatesFailure != null,
		]), () => "");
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
							// A change this page listed that the read misses was
							// handled in another window.
							session.effects.listed.inventory(read);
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
	return { rows, changes: openChanges(session, rows), failure, away };
}
