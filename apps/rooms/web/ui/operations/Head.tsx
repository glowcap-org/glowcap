// The head every Operations pane shares: what this pane shows, the reason its
// last read was refused, and the control that asks the server again. The
// refresh sits at the lead's end rather than at the pane's foot, because it
// belongs to the whole pane and a button under a table reads as acting on the
// table's last row.

import { type ReactNode, useLayoutEffect, useState } from "react";
import { useLocation } from "react-router";
import { IconButton } from "../controls/IconButton.tsx";
import { Said } from "../controls/Said.tsx";
import { classNames } from "../controls/classes.ts";
import { focusUnplaced } from "../behavior/focus.ts";
import { useSessionActs } from "../session/acts.ts";
import { useRoomsState } from "../state/use_state.ts";
import type { OperationsCapability } from "../../../lib/generated/application_data.ts";
import { opsRefresh, opsRefreshing, opsUnread } from "../../../lib/text/ops.ts";

/** The pane whose Refresh left the page while it held focus, and the history
 * entry it stood on. The head that arrives for that pane on that entry takes
 * the focus over, however much later it mounts. */
let handing: { cap: OperationsCapability; at: string } | null = null;

export function OpsHead({ cap, held = false, status = false, children }: {
	cap: OperationsCapability;
	/** A sweep or a read under way owns the next answer, so there is nothing to
	 * ask. The control stays where it is. */
	held?: boolean;
	/** The words say how things stand now, rather than what the pane is for. */
	status?: boolean;
	children: ReactNode;
}) {
	const acts = useSessionActs();
	const why = useRoomsState((state) => state.opsRefused[cap]);
	const [asking, setAsking] = useState(false);
	const refresh = `opsRefresh-${cap}`;
	const at = useLocation().key;
	useLayoutEffect(() => {
		const owed = handing;
		if (owed?.cap === cap) {
			handing = null;
			if (owed.at === at && focusUnplaced()) document.getElementById(refresh)?.focus();
		}
		return () => {
			if (document.activeElement?.id === refresh) handing = { cap, at };
		};
	}, [cap, refresh, at]);
	return (
		<div className="ops-head">
			<div className="ops-head-copy">
				<p className={classNames("lead", !status && "guidance")}>{children}</p>
				{/* Gone while the pane is asked again, so the same answer is seen to be new. */}
				<Said kind="failure">{asking ? "" : why}</Said>
			</div>
			<IconButton
				id={refresh}
				icon="retry"
				label={asking ? opsRefreshing : opsRefresh}
				size="small"
				variant="ghost"
				busy={asking}
				disabled={held}
				onClick={() => {
					setAsking(true);
					// tolerant: the read records its own refusal, drawn above.
					void acts.refreshOpsCap(cap).catch(() => {}).finally(() => setAsking(false));
				}}
			/>
		</div>
	);
}

/** A pane whose first read was refused: the reason and the way to ask again,
 * where its rows will stand. */
export function OpsUnread({ cap, what }: { cap: OperationsCapability; what: string }) {
	return (
		<div className="ops-pane">
			<OpsHead cap={cap} status>{opsUnread(what)}</OpsHead>
		</div>
	);
}
