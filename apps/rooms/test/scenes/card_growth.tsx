// An opened record's card on its own, which can be mounted before it opens, as
// a pointer reaching the line does.
import { OpenedCard, OpenedWaiting } from "../../web/ui/live/OpenedCard.tsx";
import { UNDRAWN } from "../../web/ui/live/kind.ts";

export interface Growth {
	open: boolean;
	form: "waiting" | "reading";
	/** How tall what it opens with is. */
	height?: number;
}

export function GrowingCard({ open, form, height = 400 }: Growth) {
	return (
		<OpenedCard kind={UNDRAWN} title="Record" form={form} open={open} onClose={() => {}}>
			{form === "waiting" ? <OpenedWaiting /> : <div style={{ height }}>The record</div>}
		</OpenedCard>
	);
}
