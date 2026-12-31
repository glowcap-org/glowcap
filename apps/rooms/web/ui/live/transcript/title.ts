// A producer titles a record by the first line of what a person asked, cut
// at the title's bound. The page cannot see the cut, only that a title stands
// at its bound, which is where a cut one ends.
import type { Transcript } from "../../../../lib/live/transcript.ts";
import { liveAskedFiles } from "../../../../lib/text/live_opened.ts";
import { TRANSCRIPT_MAX_TITLE_BYTES } from "../../../../lib/generated/application_data.ts";
import { lineCost } from "../../../../lib/limits.ts";

/** What a record goes by. One asked with files alone can hold no title. */
export function titleOf({ head }: Transcript): string {
	return head.title.trim() === "" ? liveAskedFiles : head.title;
}

/** Whether `title` stands at its bound, so its producer may have cut it.
 * A cut ends on a whole character, up to three bytes short of the bound. */
export function titleAtBound(title: string): boolean {
	return lineCost(title) > TRANSCRIPT_MAX_TITLE_BYTES - 4;
}
