// How a piece of work stands, as the bar at an opened view's foot, under the
// newest content, where the view grows. Every kind that tracks work draws its
// status with this bar, so a transcript and a command read the same at a
// glance: the work's one status unit (`LiveWork.tsx`), its mark on the steps'
// marks. What still runs beneath the work stands above that line, on the
// record's grid. Work that stands ready for its next ask draws no mark, since
// nothing is under way and nothing is to come. What opens another live
// object, such as the session the work runs within, stands at the line's
// right end.
import type { ComponentProps, ReactNode } from "react";
import { ControlRefused } from "./control.tsx";
import { LiveWork } from "./LiveWork.tsx";

export function LiveStatus(
	{ beneath = null, opens, className, ...work }: ComponentProps<typeof LiveWork> & {
		/** What still runs beneath the work, when the kind opens anything there. */
		beneath?: ReactNode;
		/** What opens another live object from the line's right end. */
		opens?: ReactNode;
		/** A kind's own form of the bar, such as a caption under a composer. */
		className?: string;
	},
) {
	return (
		<div className={className == null ? "live-status-bar" : `live-status-bar ${className}`}>
			{beneath}
			<div className="live-status-line">
				<LiveWork {...work} />
				{opens}
			</div>
			<ControlRefused press={work.stop} />
		</div>
	);
}
