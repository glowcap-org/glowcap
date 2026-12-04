// A producer titles a record by the first line of what a person asked, cut
// at the title's bound. The page cannot see the cut, only that a title stands
// at its bound, which is where a cut one ends.
import { lineCost, TRANSCRIPT_MAX_TITLE_BYTES } from "../../limits.ts";

/** Whether `title` stands at its bound, so its producer may have cut it.
 * A cut ends on a whole character, up to three bytes short of the bound. */
export function titleAtBound(title: string): boolean {
	return lineCost(title) > TRANSCRIPT_MAX_TITLE_BYTES - 4;
}
