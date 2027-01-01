// An opened record that grows, in the card that shows it, and a log its reader
// comes back to.
import { useLayoutEffect, useRef } from "react";
import { useEndScroll } from "../../web/ui/behavior/end_scroll.ts";
import { LiveOpenedView } from "../../web/ui/live/LiveOpenedView.tsx";
import { type LiveReading, UNDRAWN } from "../../web/ui/live/kind.ts";
import { OpenedCard } from "../../web/ui/live/OpenedCard.tsx";
import { fakeHandle } from "../support/attached_link.ts";
import type { ComponentProps } from "react";

export interface GrowingRecord {
	rows: number;
}

export function RecordCard({ rows }: GrowingRecord) {
	const body = Array.from({ length: rows }, (_, index) => (
		<li key={index} data-row={index} style={{ minHeight: 40 }}>
			Row {index}
			<div className="late" />
		</li>
	));
	return (
		<OpenedCard kind={UNDRAWN} title="Record" form="reading" open onClose={() => {}}>
			<LiveOpenedView
				frame={fakeHandle<ComponentProps<typeof LiveOpenedView>["frame"]>({
					form: "reading",
					reading: fakeHandle<LiveReading>({
						line: fakeHandle<LiveReading["line"]>({}),
						opened: fakeHandle<LiveReading["opened"]>({ label: "Record", body: <ol>{body}</ol> }),
					}),
					note: null,
					retry: false,
					dim: false,
				})}
				onRetry={() => {}}
			/>
		</OpenedCard>
	);
}

/** A log of `rows`, forty pixels each, left when its reader stood at `top`. */
export interface ReturnedLog {
	rows: number;
	top: number;
}

const noRows = () => null;

export function ReturnedTo({ rows, top }: ReturnedLog) {
	const region = useRef<HTMLDivElement>(null);
	const { acts } = useEndScroll(region, noRows, true);
	useLayoutEffect(() => acts.arrive({ line: null, past: 0, top }), [acts, top]);
	return (
		<div id="returned" ref={region} className="log-scroll end-scroll" style={{ height: 400, flex: "none" }}>
			<div className="record-body">
				<div style={{ height: rows * 40 }} />
			</div>
		</div>
	);
}
