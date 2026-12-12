import { type ReactNode, useLayoutEffect, useRef } from "react";
import { fillIn } from "./motion.ts";

/** Fade changed copy in place. Read the painted sentence so a link inside it
 * gets the same treatment as a string, without reacting to a new JSX object.
 * The surrounding surface usually owns the entrance of its initial copy. */
export function useTextArrival<T extends HTMLElement>(content: ReactNode, reveal = false) {
	const node = useRef<T>(null);
	const previous = useRef<{ node: T; text: string } | null>(null);
	const animation = useRef<Animation | undefined>(undefined);
	useLayoutEffect(() => {
		const current = node.current;
		const before = previous.current;
		const text = current?.textContent?.trim() ?? "";
		previous.current = current === null ? null : { node: current, text };
		if (before?.node === current && before.text === text) return;
		if (before?.node === current && text && animation.current?.playState === "running") return;
		animation.current?.cancel();
		animation.current = current && text && (reveal || before?.node === current) ? fillIn(current, .65) : undefined;
		// The content signals a commit. Its rendered text is the comparison.
		// eslint-disable-next-line react-hooks/exhaustive-deps
	}, [content, reveal]);
	useLayoutEffect(() => () => {
		animation.current?.cancel();
		animation.current = undefined;
		previous.current = null;
	}, []);
	return node;
}
