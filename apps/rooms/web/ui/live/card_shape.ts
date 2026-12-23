// How an opened card moves when what it holds first arrives: a record lets the
// card's foot down from where the wait ended, and a card left with only words
// draws in around them. While a record stands, its own changes move it
// (`record_travel.ts`).
import { type RefObject, useLayoutEffect, useRef } from "react";
import { fillIn, OPEN, pace, still } from "../motion.ts";
import { move } from "../panes/log_travel.tsx";
import type { Frame } from "./frame.ts";
import { letDown } from "./record_travel.ts";

interface Shape {
	form: Frame["form"];
	top: number;
	width: number;
	height: number;
}

/** Where a card of `now`'s shape has to start to be seen at `was`. A card of
 * words is centered, so it grows about its middle, and every other card hangs
 * from its top. */
export function startOffset(was: Omit<Shape, "form">, now: Omit<Shape, "form">, centered: boolean): number {
	const top = centered ? now.top + (now.height - was.height) / 2 : now.top;
	return was.top - top;
}

/** Move `card` as `form` changes. A card can be mounted before it opens, so it
 * is measured as `open` turns too. */
export function useCardShape(card: RefObject<HTMLElement | null>, form: Frame["form"], open: boolean): void {
	const stood = useRef<Shape | null>(null);
	useLayoutEffect(() => {
		const shell = card.current;
		const was = stood.current;
		// A layout size leaves out the scale the layer opens with.
		const now = shell == null ? null : {
			form,
			top: shell.offsetTop,
			width: shell.offsetWidth,
			height: shell.offsetHeight,
		};
		stood.current = now;
		// A closed card measures nothing, and a record's size has moved since it came.
		if (shell == null || now == null || was == null || was.height === 0 || now.height === 0) return;
		if (was.form === form || was.form === "reading" || still()) return;
		const name = shell.querySelector(".modal-head h2");
		if (name != null) fillIn(name);
		if (Math.abs(now.width - was.width) < 1) {
			const grew = now.height - was.height;
			if (grew < 1) return;
			const timing = pace(grew);
			const foot = shell.querySelector(".live-status-bar");
			if (foot != null) move(foot, -grew, timing);
			letDown(shell, grew, timing);
			return;
		}
		const centered = getComputedStyle(shell.parentElement ?? shell).alignItems === "center";
		shell.animate([
			{ width: `${was.width}px`, height: `${was.height}px`, translate: `0 ${startOffset(was, now, centered)}px` },
			{ width: `${now.width}px`, height: `${now.height}px`, translate: "0 0" },
		], OPEN);
	}, [card, form, open]);
}
