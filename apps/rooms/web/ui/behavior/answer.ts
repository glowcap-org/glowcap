// One question a surface puts to its session, and how the answer stands.
//
// Four things differ on screen: the answer is on its way, it came and may be
// empty, it could not be had, and it could not be had again over one that
// still stands. A surface that keeps one empty value for the first three tells
// a reader that nothing is there while it is still asking.
//
// How the wait looks is the surface's own: a link's field holds its place, a
// list says it is being read, a form draws its shape.

import { useEffect, useEffectEvent, useState } from "react";
import { refusalText } from "../../../lib/text/failure.ts";

export interface Answer<T> {
	/** What was answered, or undefined until something is. */
	readonly value: T | undefined;
	/** Why the last read failed, or null. It stands while another read runs,
	 * so its place keeps. */
	readonly refused: string | null;
	/** Whether a read is on its way. */
	readonly reading: boolean;
	/** Ask again. */
	readonly again: () => void;
}

interface Heard<T> {
	ask: () => Promise<T>;
	turn: string;
	value: T | undefined;
	refused: string | null;
}

/** The answer to `ask`, asked when it is drawn. Another `ask` is another
 * question, so nothing the last one said is shown under it. Another `version`
 * is the same question over something that changed, so its answer stands until
 * the new one lands. A null `ask` has nobody to put it to. Changing
 * who hears a refusal does not restart a read. */
export function useAnswer<T>(
	ask: (() => Promise<T>) | null,
	version = "",
	refusing?: (why: string) => void,
): Answer<T> {
	const [asked, setAsked] = useState(0);
	const [heard, setHeard] = useState<Heard<T> | null>(null);
	const report = useEffectEvent((why: string) => refusing?.(why));
	const turn = `${asked} ${version}`;
	useEffect(() => {
		if (ask == null) {
			// A closed surface can stay mounted. Release its answer and the
			// question's captured inputs, including imported session files.
			setHeard(null);
			return;
		}
		let current = true;
		const read = async () => {
			try {
				const value = await ask();
				if (current) setHeard({ ask, turn, value, refused: null });
			} catch (error) {
				if (!current) return;
				const refused = refusalText(error);
				setHeard((prior) => ({ ask, turn, value: prior?.ask === ask ? prior.value : undefined, refused }));
				report(refused);
			}
		};
		void read();
		return () => {
			current = false;
		};
	}, [ask, turn]);
	const held = heard?.ask === ask ? heard : null;
	return {
		value: held?.value,
		refused: held?.refused ?? null,
		reading: ask != null && held?.turn !== turn,
		again: () => setAsked((was) => was + 1),
	};
}
