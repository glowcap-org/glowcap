// The acts a list's rows run side by side: which rows are busy, what each was
// last refused, and the notice for one whose row has gone.
import { useState } from "react";
import { actionRefusal } from "./error_text.ts";
import { useSayLate } from "./late_refusal.ts";

export function useRowActs() {
	const sayLate = useSayLate();
	const [busy, setBusy] = useState<ReadonlySet<string>>(() => new Set());
	const [whys, setWhys] = useState<Readonly<Record<string, string>>>({});
	return {
		busy,
		/** What `row` was last refused, or "". */
		why: (row: string) => whys[row] ?? "",
		/** Forget what `row` was refused, or every row. */
		clear: (row?: string) => setWhys((prior) => row === undefined ? {} : { ...prior, [row]: "" }),
		/** Start the act of `row`, unless it already runs. `late` words its
		 * refusal for a notice, and `landed` follows a success. */
		run(row: string, act: () => Promise<string>, late: (why: string) => string, landed = () => {}): void {
			if (busy.has(row)) return;
			setBusy((prior) => new Set(prior).add(row));
			setWhys((prior) => ({ ...prior, [row]: "" }));
			void actionRefusal(act).then((why) => {
				sayLate(why, late);
				setWhys((prior) => ({ ...prior, [row]: why }));
				setBusy((prior) => {
					const next = new Set(prior);
					next.delete(row);
					return next;
				});
				if (why === "") landed();
			});
		},
	};
}
