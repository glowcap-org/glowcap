// Where the rest of a turn's title is. A producer titles a record by the
// first line of what a person asked, cut at the title's bound, and keeps the
// ask whole as the record's first step (`Asked.tsx`), right under the title,
// so the title's rest is one glance away. Once the record no longer keeps
// that step, a title the producer cut says so on the line under it
// (`Clamp.tsx` holds the rules every cut follows).
import type { Transcript } from "../../../../lib/live/transcript.ts";
import { liveAskNotKept } from "../../../../lib/text/live_opened.ts";
import { titleAtBound } from "./title.ts";

/** Whether `value`'s title was cut short of an ask the record no longer
 * keeps, so nothing on the page holds its rest. */
export function titleCut(value: Transcript): boolean {
	return !value.entries.some((entry) => entry.voice === "person") && titleAtBound(value.head.title);
}

export function AskRest() {
	return liveAskNotKept;
}
