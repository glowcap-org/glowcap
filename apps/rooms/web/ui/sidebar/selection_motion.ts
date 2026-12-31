import { type RefObject, useLayoutEffect, useRef } from "react";
import { still, TRAVEL } from "../behavior/motion.ts";

type Mark = {
	row: HTMLElement;
	inset: number;
	bottom: number;
	moving?: { animation: Animation; dx: number; dy: number; stretch: number };
};

function bounds(mark: Mark) {
	const rect = mark.row.getBoundingClientRect();
	const remaining = 1 - (mark.moving?.animation.effect?.getComputedTiming().progress ?? 1);
	return {
		x: rect.left + (mark.moving?.dx ?? 0) * remaining,
		y: rect.top + mark.inset + (mark.moving?.dy ?? 0) * remaining,
		height: (rect.height - mark.inset - mark.bottom) * (1 + ((mark.moving?.stretch ?? 1) - 1) * remaining),
	};
}

/** Move the existing selection bar. Keep each row and its buttons in place. */
export function useRailSelectionMotion(rail: RefObject<HTMLDivElement | null>, key: string | null): void {
	const selected = useRef<Mark | undefined>(undefined);
	useLayoutEffect(() => {
		const region = rail.current;
		const row = region?.querySelector<HTMLElement>("#roomList li.here, #dmList li.here");
		const previous = selected.current;
		if (!row || !region) {
			previous?.moving?.animation.cancel();
			selected.current = undefined;
			return;
		}
		if (row === previous?.row) return;

		const style = getComputedStyle(row, "::before");
		const current: Mark = {
			row,
			inset: parseFloat(style.top),
			bottom: parseFloat(style.bottom),
		};
		selected.current = current;
		const from = previous?.row.isConnected ? bounds(previous) : null;
		previous?.moving?.animation.cancel();
		if (
			from === null || still() || typeof KeyframeEffect === "undefined" ||
			!("pseudoElement" in KeyframeEffect.prototype)
		) {
			return;
		}

		const clip = region.getBoundingClientRect();
		const to = bounds(current);
		if (
			from.y < clip.top || from.y + from.height > clip.bottom || to.y < clip.top || to.y + to.height > clip.bottom
		) {
			return;
		}
		if (!(from.height > 0 && to.height > 0)) return;
		const dx = from.x - to.x;
		const dy = from.y - to.y;
		const stretch = from.height / to.height;
		const animation = row.animate(
			[
				{
					transform: `translate(${dx}px, ${dy}px) scaleY(${stretch})`,
					transformOrigin: "top left",
				},
				{ transform: "none", transformOrigin: "top left" },
			],
			{ ...TRAVEL, pseudoElement: "::before" },
		);
		current.moving = { animation, dx, dy, stretch };
	}, [key, rail]);
}
