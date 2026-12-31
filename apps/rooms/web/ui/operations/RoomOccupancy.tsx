// How many are in a room, or how long an empty private room has left.
import { useEffect, useState } from "react";
import type { StewardshipView } from "../state/operations/capabilities.ts";
import { operatorRoomExpires, operatorRoomExpiring, operatorRoomMembers } from "../../../lib/text/operator.ts";

export function RoomOccupancy({ row }: { row: StewardshipView }) {
	return (
		<span className="entry-meta">
			{row.expiresAt === null ? operatorRoomMembers(row.members) : <Countdown until={row.expiresAt} />}
		</span>
	);
}

/** Redraws itself alone, once a second, and stops when nothing is left. */
function Countdown({ until }: { until: number }) {
	const [now, setNow] = useState(Date.now);
	const left = Math.max(0, until - now);
	useEffect(() => {
		if (left === 0) return;
		// Wakes as the shown second ends, so a late timer never skips one twice.
		const timer = setTimeout(() => setNow(Date.now()), left % 1000 || 1000);
		return () => clearTimeout(timer);
	}, [left]);
	return left === 0 ? operatorRoomExpiring : operatorRoomExpires(Math.ceil(left / 1000));
}
