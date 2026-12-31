// Failures a list reports, newest first, with repeats folded into a count.
import type { TroubleRow } from "../state/operations/capabilities.ts";

export function TroubleList({ rows }: { rows: readonly Pick<TroubleRow, "source" | "reason" | "count">[] }) {
	return (
		<ul className="ops-trouble">
			{rows.map((row, at) => (
				<li key={`${row.source}:${row.reason}:${at}`} tabIndex={-1}>
					<span className="ops-kind">{row.source}</span>
					<span className="entry-meta ops-note">{row.reason}</span>
					{row.count > 1 && <span className="ops-trouble-count">×{row.count}</span>}
				</li>
			))}
		</ul>
	);
}
