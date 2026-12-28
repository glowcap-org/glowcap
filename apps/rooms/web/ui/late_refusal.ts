// A refusal whose control has gone or is hidden: the card closed, the row left,
// or the sidebar was put away while its act was still running. The reader
// cannot see it where it was pressed, so it is
// raised as a notice that names what it was about.
import { useContext, useEffect, useRef, useState } from "react";
import { type ActionRun, SurfaceShown, useAsyncAction } from "./async_action.ts";
import { useRoomsProjection } from "./hooks.ts";
import { toast } from "./store/chrome.ts";

/** What `useAsyncAction` calls once its control has gone. */
export function useLateRefusal(say: (why: string) => string): (why: string) => void {
	const projection = useRoomsProjection();
	return (why) => toast(projection, "failure", say(why));
}

/** A row's act that asks before it runs. Opening or closing the question puts
 * away the last refusal, and an act that went through closes it. `question` is
 * what its `Confirm` takes. `say` words a refusal whose row has gone. */
export function useAskedAction(
	work: () => Promise<string | void>,
	say: (why: string) => string,
): {
	readonly asking: boolean;
	readonly ask: (asked: boolean) => void;
	readonly act: ActionRun<[]>;
	readonly question: { busy: boolean; onKeep(): void; onCommit(): void };
} {
	const [asking, setAsking] = useState(false);
	const act = useAsyncAction(async () => {
		const why = await work();
		if (!why) setAsking(false);
		return why;
	}, useLateRefusal(say));
	const ask = (asked: boolean) => {
		act.clear();
		setAsking(asked);
	};
	const question = { busy: act.busy, onKeep: () => ask(false), onCommit: () => void act.run() };
	return { asking, ask, act, question };
}

/** The same for a surface that shows its own answers. Call it with each
 * answer: it raises one only once the surface has gone, or while `shown` is
 * false for one drawn on a card that closes around it. An answer is a refusal
 * unless `kind` says it is not. */
export function useSayLate<Answer extends string>(
	shown = true,
): (answer: Answer, say: (answer: Answer) => string, kind?: "failure" | "success") => void {
	const projection = useRoomsProjection();
	const surface = useContext(SurfaceShown);
	const visible = surface && shown;
	const drawn = useRef(true);
	useEffect(() => {
		drawn.current = visible;
		return () => {
			drawn.current = false;
		};
	}, [visible]);
	return (answer, say, kind = "failure") => {
		if (answer !== "" && !drawn.current) toast(projection, kind, say(answer));
	};
}
