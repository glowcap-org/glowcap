// What every operator section does with a press.
//
// Each section is an inventory of one thing the directory holds, and each row
// offers the same shape of act: ask, then commit, then either the row leaves
// or it says why it could not. That shape is here once, so a section file is
// the list it draws and nothing else.

import { type ReactNode, useRef, useState } from "react";
import { Button } from "../Button.tsx";
import { Confirm } from "../Confirm.tsx";
import { Said } from "../Said.tsx";
import { useRoomsSession } from "../controller/session.ts";
import type { RoomsSessionController } from "../controller/session.ts";
import { pressRefused } from "../../../lib/text/controls.ts";
import { actionRefusal } from "../async_action.ts";
import { useLateRefusal, useSayLate } from "../late_refusal.ts";
import { sessionConfirmKeep } from "../../../lib/text/session.ts";
import { useOperatorActivity } from "./operator_activity.tsx";

export interface OperatorActs {
	/** Which row is holding its question open, keyed by the caller's own key. */
	readonly confirming: string | null;
	/** A sweep is retiring rows, so no row starts an act of its own. */
	readonly locked: boolean;
	/** Whether a row's act is in flight. */
	readonly busy: (key: string) => boolean;
	/** The refusal a row's act met, drawn where the act was pressed. */
	refusal(key: string): ReactNode;
	/** The quiet button that opens a row's question, held while it is open. */
	asker(key: string, label: string, ariaLabel?: string): ReactNode;
	/** End the questions and drop the refusals under `keys`, when the rows
	 * that raised them leave the page. */
	dismiss(keys: readonly string[]): void;
	/** Run a row's act, keeping its refusal on the row that asked. Once that row
	 * has gone, a notice says it by the `label` pressed and what it was `about`.
	 * One that only reads passes no label, and its refusal goes with the row. */
	run(key: string, request: () => Promise<string>, label?: string, about?: string): void;
	/** The row's question, drawn only while that row is the one asking, and the
	 * refusal its act met. The question stands beside the refusal until it is
	 * answered or put away. */
	confirm(key: string, say: string, label: string, request: () => Promise<string>, about?: string): ReactNode;
	/** The verbs a section calls, so a section file needs no hook of its own. */
	readonly session: RoomsSessionController;
}

export function useOperatorActs(selection: string | undefined): OperatorActs {
	const session = useRoomsSession();
	const { sweeping } = useOperatorActivity();
	const [busy, setBusy] = useState<ReadonlySet<string>>(() => new Set());
	const [confirming, setConfirming] = useState<string | null>(null);
	const [why, setWhy] = useState<Partial<Record<string, string>>>({});
	const running = useRef(new Set<string>());
	const sayLate = useSayLate();
	const notice = useLateRefusal((why) => why);
	/** The acts in flight whose rows have been put away. */
	const putAway = useRef(new Set<string>());
	const dropWhy = (keys: readonly string[]) =>
		setWhy((prior) => {
			const next = { ...prior };
			for (const key of keys) delete next[key];
			return next;
		});
	/** Open or close a row's question, which puts away its last refusal. */
	const ask = (key: string, asked: boolean) => {
		dropWhy([key]);
		setConfirming(asked ? key : null);
	};
	const run: OperatorActs["run"] = (key, request, label, about) => {
		if (selection == null || running.current.has(key) || sweeping) return;
		// Whether this act is the commitment of a question already open on its
		// row. An act pressed without one (a grant, a reset) must not put away
		// a question the reader opened while it was in flight, and rows reuse one
		// key for both acts, so settling cannot tell them apart by key alone.
		const commitsQuestion = confirming === key;
		running.current.add(key);
		setBusy((prior) => new Set(prior).add(key));
		dropWhy([key]);
		void (async () => {
			const refused = await actionRefusal(() => session.runOperatorInventoryAction(selection, request));
			running.current.delete(key);
			setBusy((prior) => {
				const next = new Set(prior);
				next.delete(key);
				return next;
			});
			const gone = putAway.current.delete(key);
			if (refused === "") {
				if (commitsQuestion) setConfirming((current) => current === key ? null : current);
				return;
			}
			const said = (why: string) => pressRefused(label ?? "", why, about);
			if (gone) {
				if (label != null) notice(said(refused));
				return;
			}
			setWhy((prior) => ({ ...prior, [key]: refused }));
			if (label != null) sayLate(refused, said);
		})();
	};
	const refusal = (key: string) => why[key] != null && <Said kind="failure">{why[key]}</Said>;
	const acts: OperatorActs = {
		confirming,
		locked: sweeping,
		busy: (key) => busy.has(key),
		refusal,
		dismiss: (keys) => {
			for (const key of keys) if (running.current.has(key)) putAway.current.add(key);
			if (confirming !== null && keys.includes(confirming)) setConfirming(null);
			dropWhy(keys);
		},
		run,
		session,
		asker: (key, label, ariaLabel) => (
			<Button
				variant="quiet"
				disabled={confirming === key || sweeping}
				aria-label={ariaLabel}
				onClick={() => {
					if (!sweeping) ask(key, true);
				}}
			>
				{label}
			</Button>
		),
		confirm: (key, say, label, request, about) => (
			<>
				{confirming === key && (
					<Confirm
						label={label}
						say={say}
						keep={sessionConfirmKeep}
						commit={label}
						busy={busy.has(key)}
						onKeep={() => ask(key, false)}
						onCommit={() => run(key, request, label, about)}
					/>
				)}
				{refusal(key)}
			</>
		),
	};
	return acts;
}
