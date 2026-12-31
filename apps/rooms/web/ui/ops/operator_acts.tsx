// What every operator section does with a press.
//
// Each section is an inventory of one thing the directory holds, and each row
// offers the same shape of act: ask, then commit, then either the row leaves
// or it says why it could not. That shape is here once, so a section file is
// the list it draws and nothing else.

import { type ComponentProps, type ReactNode, useEffect, useRef, useState } from "react";
import { Button } from "../controls/Button.tsx";
import { Confirm } from "../controls/Confirm.tsx";
import { Said } from "../controls/Said.tsx";
import { useRoomsSession } from "../controller/session.ts";
import { pressRefused } from "../../../lib/text/controls.ts";
import { actionRefusal } from "../behavior/async_action.ts";
import { useLateRefusal, useSayLate } from "../behavior/late_refusal.ts";
import { sessionConfirmKeep } from "../../../lib/text/session.ts";
import { useOperatorActivity } from "./operator_activity.tsx";

/** What a press on a row sends. */
interface OperatorAct {
	/** The act in full, on the button that commits it. One that only reads has
	 * none, and its refusal goes with the row. */
	label?: string;
	request: () => Promise<string>;
	/** Which row, for a refusal that lands after the row has gone. */
	about?: string;
	/** The answer where the row stays and nothing on it changes. */
	done?: string;
}

/** A row's question and the act it commits. */
interface OperatorQuestion extends OperatorAct {
	/** What the act costs. */
	say: string;
	label: string;
}

export interface OperatorActs {
	/** A sweep is retiring rows, so no row starts an act of its own. */
	readonly locked: boolean;
	/** Whether a row's act is in flight. */
	readonly busy: (key: string) => boolean;
	/** Whether a row's question is open. */
	readonly asking: boolean;
	/** The refusal a row's act met, drawn where the act was pressed. */
	refusal(key: string): ReactNode;
	/** The quiet button that opens a row's question, gone while it is open and
	 * busy while its act runs. `name` says which row it acts on for a screen
	 * reader, which hears a list of these buttons apart from their rows. */
	asker(key: string, label: string, name?: string): ReactNode;
	/** End the questions and drop the refusals under `keys`, when the rows
	 * that raised them leave the page. */
	dismiss(keys: readonly string[]): void;
	/** Run a row's act, keeping its refusal on the row that asked. Once that row
	 * has gone, a notice says it by the `label` pressed and what it was `about`. */
	run(key: string, act: OperatorAct): void;
	/** The row's question, drawn only while that row is the one asking, and the
	 * answer its act met. The question stands beside a refusal until it is
	 * answered or put away. */
	confirm(key: string, question: OperatorQuestion): ReactNode;
}

/** What `key`'s button and its question are both found by. One takes the
 * other's place, so they are never on the page together. */
const askId = (key: string) => `operatorAsk-${key}`;

/** Whether the row that asks `key`'s question is on the page. */
const drawn = (key: string) => document.getElementById(askId(key)) !== null;

/** One open question. It asks about the row as it was when it opened, so a row
 * that changes while it stands is refused by the directory with the reason. */
function Asked({ about, onCommit, ...controls }: {
	about: OperatorQuestion;
	onCommit(question: OperatorQuestion): void;
} & Pick<ComponentProps<typeof Confirm>, "id" | "busy" | "commitDisabled" | "onKeep">) {
	const [question] = useState(about);
	const { label, say } = question;
	return (
		<Confirm
			{...controls}
			label={label}
			say={say}
			keep={sessionConfirmKeep}
			commit={label}
			onCommit={() => onCommit(question)}
		/>
	);
}

export function useOperatorActs(selection: string): OperatorActs {
	const session = useRoomsSession();
	const { sweeping } = useOperatorActivity();
	const [busy, setBusy] = useState<ReadonlySet<string>>(() => new Set());
	const [confirming, setConfirming] = useState<string | null>(null);
	const [why, setWhy] = useState<Partial<Record<string, string>>>({});
	const [done, setDone] = useState<Partial<Record<string, string>>>({});
	const running = useRef(new Set<string>());
	const sayLate = useSayLate();
	const notice = useLateRefusal((why) => why);
	/** The acts in flight whose rows have been put away. */
	const putAway = useRef(new Set<string>());
	const without = (keys: readonly string[]) => (prior: Partial<Record<string, string>>) => {
		if (!keys.some((key) => key in prior)) return prior;
		const next = { ...prior };
		for (const key of keys) delete next[key];
		return next;
	};
	const dropWhy = (keys: readonly string[]) => {
		setWhy(without(keys));
		setDone(without(keys));
	};
	/** Open or close a row's question, which puts away its last refusal. */
	const ask = (key: string, asked: boolean) => {
		dropWhy([key]);
		setConfirming(asked ? key : null);
	};
	const run = (key: string, { request, label, about, done: answer }: OperatorAct) => {
		if (running.current.has(key) || sweeping) return;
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
			// A row a search took off the page while its act ran left no question.
			const left = commitsQuestion && !drawn(key);
			const gone = putAway.current.delete(key) || left;
			if (refused === "") {
				if (!commitsQuestion) return;
				setConfirming((current) => current === key ? null : current);
				if (answer != null && !gone) setDone((prior) => ({ ...prior, [key]: answer }));
				return;
			}
			if (!gone) setWhy((prior) => ({ ...prior, [key]: refused }));
			if (label == null) return;
			const said = (why: string) => pressRefused(label, why, about);
			if (gone) notice(said(refused));
			else sayLate(refused, said);
		})();
	};
	// A row a search took off the page takes its open question with it, so
	// the question is not standing there, and taking focus, when the row returns.
	// oxlint-disable-next-line react/exhaustive-deps -- the rows on the page are read after each draw, and the write is guarded
	useEffect(() => {
		if (confirming !== null && !running.current.has(confirming) && !drawn(confirming)) setConfirming(null);
	});
	const refusal = (key: string) => why[key] != null && <Said kind="failure">{why[key]}</Said>;
	const acts: OperatorActs = {
		locked: sweeping,
		busy: (key) => busy.has(key),
		asking: confirming !== null,
		refusal,
		dismiss: (keys) => {
			for (const key of keys) if (running.current.has(key)) putAway.current.add(key);
			if (confirming !== null && keys.includes(confirming)) setConfirming(null);
			dropWhy(keys);
		},
		run,
		asker: (key, label, name) => (
			<>
				{confirming !== key && (
					<Button
						id={askId(key)}
						variant="quiet"
						busy={busy.has(key)}
						disabled={sweeping}
						aria-label={name}
						onClick={() => {
							if (!sweeping) ask(key, true);
						}}
					>
						{label}
					</Button>
				)}
			</>
		),
		confirm: (key, question) => (
			<>
				{confirming === key && (
					<Asked
						id={askId(key)}
						about={question}
						busy={busy.has(key)}
						commitDisabled={sweeping}
						onKeep={() => ask(key, false)}
						onCommit={(act) => run(key, act)}
					/>
				)}
				{done[key] != null && <Said kind="success">{done[key]}</Said>}
				{refusal(key)}
			</>
		),
	};
	return acts;
}
