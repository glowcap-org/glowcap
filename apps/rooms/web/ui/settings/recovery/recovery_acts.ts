// The acts on unfinished changes, and what each one met. Every change is its
// own: one that waits for a reply holds back no other, so several run at once.
// Access being taken in goes in turn, because each one is saved over the last
// and one that keeps losing that race is given up.

import { withCleanup } from "../../behavior/async_action.ts";
import { useEffect, useEffectEvent, useRef, useState } from "react";
import { invariant } from "../../../../lib/invariant.ts";
import { refusalText } from "../../../../lib/text/failure.ts";
import { recoveryEnded } from "../../../../lib/text/recovery.ts";
import { useRoomsStore } from "../../state/use_state.ts";
import { useSayLate } from "../../behavior/late_refusal.ts";
import { actVerdicts, type EndedSaid } from "../../session/changes/open_changes.ts";
import type { RoomsSession } from "../../session/session.ts";
import { confirmSentOperations, releaseSentLine } from "../../state/all.ts";

type RecoveryAct = "complete" | "acquire" | "release";

export type RecoveryActs = ReturnType<typeof useRecoveryActs>;

/** What an act said goes when its card closes, and one that ends after that is
 * a notice. */
export function useRecoveryActs(session: RoomsSession, open: boolean) {
	const store = useRoomsStore();
	const sayLate = useSayLate(open);
	const shown = useRef(open);
	const verdicts = useRef<ReturnType<typeof actVerdicts> | null>(null);
	const [acting, setActing] = useState<ReadonlyMap<string, RecoveryAct>>(new Map());
	const [said, setSaid] = useState<Readonly<Record<string, string>>>({});
	const [ended, setEnded] = useState<Readonly<Record<string, EndedSaid>>>({});
	useEffect(() => {
		shown.current = open;
		if (open) return;
		setSaid({});
		setEnded({});
	}, [open]);
	const notify = useEffectEvent((words: string) => sayLate(words, (said) => said));
	// Heard for as long as an act can run, which outlasts the open card.
	useEffect(() => {
		const heard = actVerdicts(session.effects, (id, end) => {
			if (shown.current) setEnded((prior) => ({ ...prior, [id]: end }));
			else if (!end.committed) notify(end.words);
		});
		verdicts.current = heard;
		return () => {
			heard.stop();
			verdicts.current = null;
		};
	}, [session]);

	const lastTaken = useRef<Promise<void>>(Promise.resolve());
	const takeInTurn = (id: string): Promise<void> => {
		const taken = lastTaken.current.then(() => session.requests.recoverAcquisition(id));
		lastTaken.current = taken.catch(() => {}); // tolerant: the act itself reports it.
		return taken;
	};
	const perform = async (id: string, act: RecoveryAct): Promise<void> => {
		if (act === "acquire") return await takeInTurn(id);
		if (act === "complete") return await session.completeOperation(id);
		// A receipt whose result was already adopted is kept: the workspace
		// holds what it made, so a sent line is confirmed, not marked unsent.
		const answer = await session.releaseOperation(id);
		switch (answer) {
			case "released":
				releaseSentLine(store, id);
				break;
			case "kept":
				confirmSentOperations(store, new Set([id]));
				break;
			default: {
				const undecided: never = answer;
				invariant(false, `undecided release answer: ${String(undecided)}`);
			}
		}
	};
	return {
		/** The act each change is on. */
		acting,
		/** Why the last act on a change did not go through, by its id. */
		said,
		/** What became of each change an act here ended, by its id. Its row is
		 * gone, so the words name the change. */
		ended,
		/** Act on the change `label` names, and answer whether it went through. */
		async run(id: string, act: RecoveryAct, label: string): Promise<boolean> {
			if (acting.has(id)) return false;
			setActing((prior) => new Map(prior).set(id, act));
			setSaid((prior) => ({ ...prior, [id]: "" }));
			return await withCleanup(async () => {
				const heard = verdicts.current;
				await (heard == null ? perform(id, act) : heard.run(id, label, () => perform(id, act)));
				return true;
			}, () => {
				setActing((prior) => new Map([...prior].filter(([held]) => held !== id)));
			}, (error) => {
				const why = refusalText(error);
				// A refusal that settled the change takes its row, so it is said
				// over the list.
				const gone = act === "acquire" && ![...session.requests.pending, ...session.pending].includes(id);
				if (shown.current && gone) {
					setEnded((prior) => ({
						...prior,
						[id]: { words: recoveryEnded(label, why), committed: false },
					}));
				} else if (shown.current) setSaid((prior) => ({ ...prior, [id]: why }));
				sayLate(why, (words) => recoveryEnded(label, words));
				return false;
			});
		},
	};
}
