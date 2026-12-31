// Reading an operator's lists for one asker, where only the newest answer counts.

import { useCallback, useEffect, useEffectEvent, useLayoutEffect, useRef, useState } from "react";
import { actionRefusal } from "../behavior/async_action.ts";

/** One read at a time, answered by `then` once the page has drawn what the read
 * brought. A newer read, `stop` or leaving the page ends the one before. */
export function useReading<T>(then: (asked: T, refused: string) => void) {
	const [turn, setTurn] = useState<{ asked: T; refused?: string } | null>(null);
	const own = useRef<object | null>(null);
	useLayoutEffect(() => () => {
		own.current = null;
	}, []);
	const answered = useEffectEvent(then);
	useEffect(() => {
		if (turn?.refused == null) return;
		setTurn(null);
		answered(turn.asked, turn.refused);
	}, [turn]);
	const stop = useCallback(() => {
		own.current = null;
		setTurn(null);
	}, []);
	return {
		asked: turn?.asked,
		async read(asked: T, request: (on: () => boolean) => Promise<string>) {
			const mine = own.current = {};
			const on = () => own.current === mine;
			setTurn({ asked });
			const refused = await actionRefusal(() => request(on));
			if (on()) setTurn({ asked, refused });
		},
		stop,
	};
}
