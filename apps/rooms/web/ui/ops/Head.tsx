// The head every Operations pane shares: what this pane shows, the reason its
// last read was refused, and the control that asks the server again. The
// refresh sits at the lead's end rather than at the pane's foot, because it
// belongs to the whole pane and a button under a table reads as acting on the
// table's last row.

import { type ReactNode, useState } from "react";
import { IconButton } from "../IconButton.tsx";
import { Said } from "../Said.tsx";
import { classNames } from "../classes.ts";
import { useRoomsSession } from "../controller/session.ts";
import { useRoomsState } from "../hooks.ts";
import type { OperationsCapability } from "../application_data.ts";
import { opsRefresh, opsRefreshing, opsUnread } from "../../../lib/text/ops.ts";

export function OpsHead({ cap, held = false, status = false, children }: {
	cap: OperationsCapability;
	/** A sweep or a read under way owns the next answer, so there is nothing to ask. */
	held?: boolean;
	/** The words say how things stand now, rather than what the pane is for. */
	status?: boolean;
	children: ReactNode;
}) {
	const session = useRoomsSession();
	const why = useRoomsState((state) => state.opsRefused[cap]);
	const [asking, setAsking] = useState(false);
	return (
		<div className="ops-head">
			<div className="ops-head-copy">
				<p className={classNames("lead", !status && "guidance")}>{children}</p>
				{/* Gone while the pane is asked again, so the same answer is seen to be new. */}
				<Said kind="failure">{asking ? "" : why}</Said>
			</div>
			{!held && (
				<IconButton
					icon="retry"
					label={asking ? opsRefreshing : opsRefresh}
					title={asking ? opsRefreshing : opsRefresh}
					size="small"
					variant="ghost"
					className="ops-refresh"
					busy={asking}
					onClick={() => {
						setAsking(true);
						// tolerant: the read records its own refusal, drawn above.
						void session.refreshOpsCap(cap).catch(() => {}).finally(() => setAsking(false));
					}}
				/>
			)}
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
